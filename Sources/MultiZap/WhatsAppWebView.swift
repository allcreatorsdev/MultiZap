import SwiftUI
import WebKit
import UserNotifications

/// Gerencia o ciclo de vida dos webviews por conta conforme o modo:
/// - alive:   sempre montado (conectado, notifica na hora).
/// - polling: hiberna (sem webview) e acorda a cada N min pra checar.
/// - manual:  só existe quando a conta está selecionada.
/// A conta selecionada está sempre montada (você está vendo ela).
@MainActor
final class WebPool: ObservableObject {
    static let shared = WebPool()

    @Published private(set) var unread: [UUID: Int] = [:]
    /// Contas cujos webviews estão montados agora (a UI renderiza só estas).
    @Published private(set) var mountedIDs: [UUID] = []

    private var views: [UUID: WKWebView] = [:]
    private var observations: [UUID: NSKeyValueObservation] = [:]
    private var delegates: [UUID: WebNavigator] = [:]
    private var bridges: [UUID: WebBridge] = [:]

    // Estado de polling
    private var pollingNow: Set<UUID> = []
    private var lastPoll: [UUID: Date] = [:]
    private var lastNotifiedUnread: [UUID: Int] = [:]
    private var pollWork: [UUID: DispatchWorkItem] = [:]
    private var pollTimer: Timer?

    /// Quanto tempo o webview fica acordado numa checagem de polling.
    private static let pollWindow: TimeInterval = 25
    private static let maxPhotoSize = 1_048_576

    private static let desktopUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 " +
        "(KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    private init() {
        let nc = NotificationCenter.default
        for name in [NSApplication.didBecomeActiveNotification,
                     NSApplication.didResignActiveNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.applyVisibility() }
            }
        }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollTick() }
        }
    }

    // MARK: - Reconciliação (quem deve estar montado)

    func reconcile() {
        let store = AccountStore.shared
        let selected = BackgroundNotifications.isWorker ? nil : store.selectedID

        var desired = Set<UUID>()
        for acc in store.accounts {
            if acc.id == selected { desired.insert(acc.id) }
            else if acc.mode == .alive { desired.insert(acc.id) }
        }
        desired.formUnion(pollingNow)
        desired.subtract(store.sessionsBeingCleared)

        for id in Array(views.keys) where !desired.contains(id) {
            teardown(id)
        }
        for acc in store.accounts where desired.contains(acc.id) {
            ensureLive(acc)
        }

        mountedIDs = store.accounts.map(\.id).filter { views.keys.contains($0) }
        setVisibility(selected: selected)
    }

    func mountedWebView(_ id: UUID) -> WKWebView? { views[id] }

    // MARK: - Criação / destruição

    private func ensureLive(_ account: Account) {
        guard views[account.id] == nil else { return }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: account.id)
        config.preferences.inactiveSchedulingPolicy = .none
        config.mediaTypesRequiringUserActionForPlayback = []

        let ucc = WKUserContentController()
        ucc.addUserScript(WKUserScript(source: Self.visibilityJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.addUserScript(WKUserScript(source: Self.notificationJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.addUserScript(WKUserScript(source: Self.identityJS, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        let bridge = WebBridge(accountID: account.id)
        ucc.add(bridge, name: "notify")
        ucc.add(bridge, name: "identity")
        bridges[account.id] = bridge
        config.userContentController = ucc

        let initialFrame = NSRect(x: 0, y: 0, width: 900, height: 600)
        let webView = WKWebView(frame: initialFrame, configuration: config)
        webView.customUserAgent = Self.desktopUserAgent
        webView.allowsBackForwardNavigationGestures = false

        let navigator = WebNavigator()
        webView.navigationDelegate = navigator
        webView.uiDelegate = navigator
        delegates[account.id] = navigator

        observations[account.id] = webView.observe(\.title, options: [.new]) { [weak self] observedView, change in
            let title = (change.newValue ?? nil) ?? ""
            let count = Self.unreadCount(from: title)
            Task { @MainActor [weak observedView] in
                guard let self, let observedView, self.views[account.id] === observedView else { return }
                self.setUnread(count, for: account.id)
            }
        }

        webView.load(URLRequest(url: WhatsAppSite.url))
        views[account.id] = webView
    }

    /// Destrói o webview (libera RAM) mas mantém a sessão em disco e a foto.
    private func teardown(_ id: UUID) {
        // Guarda o último não lido conhecido para o polling só avisar novidades.
        if lastNotifiedUnread[id] == nil { lastNotifiedUnread[id] = unread[id] ?? 0 }
        observations[id]?.invalidate(); observations[id] = nil
        delegates[id] = nil
        bridges[id] = nil
        if let wv = views[id] {
            wv.configuration.userContentController.removeAllScriptMessageHandlers()
            wv.stopLoading()
            wv.removeFromSuperview()
        }
        views[id] = nil
    }

    func clearSession(_ id: UUID) async {
        pollWork.removeValue(forKey: id)?.cancel()
        pollingNow.remove(id)
        teardown(id)
        unread[id] = nil
        lastPoll[id] = nil
        lastNotifiedUnread[id] = nil
        reconcile()
        updateDockBadge()
        await Self.clearSessionData(for: id)
    }

    static func clearSessionData(for id: UUID) async {
        let dataStore = WKWebsiteDataStore(forIdentifier: id)
        await dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    func reload(_ id: UUID?) {
        guard let id, let webView = views[id] else { return }
        webView.reload()
    }

    // MARK: - Polling

    private func pollTick() {
        let store = AccountStore.shared
        let selected = BackgroundNotifications.isWorker ? nil : store.selectedID
        let interval = TimeInterval(max(1, store.pollMinutes) * 60)
        let now = Date()
        for acc in store.accounts where acc.mode == .polling && acc.id != selected &&
            !pollingNow.contains(acc.id) && !store.sessionsBeingCleared.contains(acc.id) {
            let last = lastPoll[acc.id] ?? .distantPast
            if now.timeIntervalSince(last) >= interval {
                startPoll(acc.id)
            }
        }
    }

    private func startPoll(_ id: UUID) {
        pollingNow.insert(id)
        reconcile() // monta o webview (fora da tela) pra ele conectar
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.finishPoll(id) }
        }
        pollWork[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pollWindow, execute: work)
    }

    private func finishPoll(_ id: UUID) {
        guard pollingNow.remove(id) != nil else { return }
        pollWork[id] = nil
        lastPoll[id] = Date()

        let count = unread[id] ?? 0
        let previouslyNotified = lastNotifiedUnread[id] ?? 0
        if count > previouslyNotified {
            postGenericNotification(accountID: id, count: count)
        }
        lastNotifiedUnread[id] = count

        reconcile() // hiberna de novo (a menos que tenha virado selecionada)
    }

    // MARK: - Visibilidade (contas 'alive' de fundo precisam notificar)

    func setVisibility(selected: UUID?) {
        let appActive = NSApplication.shared.isActive
        for (id, webView) in views {
            let hidden = !appActive || id != selected
            webView.evaluateJavaScript("window.__mzSetHidden && window.__mzSetHidden(\(hidden))",
                                       completionHandler: nil)
        }
    }

    func applyVisibility() { setVisibility(selected: AccountStore.shared.selectedID) }

    // MARK: - Mensagens do JS

    fileprivate func handleBridge(name: String, body: Any, accountID: UUID) {
        guard let dict = body as? [String: Any] else { return }
        switch name {
        case "notify":
            // Durante um poll usamos a notificação genérica (evita spam do sync).
            if pollingNow.contains(accountID) { return }
            let sender = (dict["title"] as? String)?.trimmingCharacters(in: .whitespaces) ?? "WhatsApp"
            let text = (dict["body"] as? String) ?? ""
            postContentNotification(accountID: accountID, sender: sender, text: text)
        case "identity":
            if let name = dict["name"] as? String { AccountStore.shared.applyAutoName(name, to: accountID) }
            if let photoURL = dict["photoURL"] as? String { downloadPhoto(urlString: photoURL, for: accountID) }
            if let photoData = dict["photoData"] as? String,
               photoData.utf8.count <= (Self.maxPhotoSize + 2) / 3 * 4,
               let data = Data(base64Encoded: photoData) {
                savePhoto(data, for: accountID)
            }
        default:
            break
        }
    }

    private func postContentNotification(accountID: UUID, sender: String, text: String) {
        let accountName = AccountStore.shared.accounts.first { $0.id == accountID }?.displayName
        let content = UNMutableNotificationContent()
        content.title = sender
        if let accountName, accountName != sender { content.subtitle = accountName }
        content.body = text
        content.sound = .default
        content.userInfo = ["accountID": accountID.uuidString]
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    private func postGenericNotification(accountID: UUID, count: Int) {
        let name = AccountStore.shared.accounts.first { $0.id == accountID }?.displayName ?? "WhatsApp"
        let content = UNMutableNotificationContent()
        content.title = name
        content.body = count == 1 ? "1 nouveau message" : "\(count) nouveaux messages"
        content.sound = .default
        content.userInfo = ["accountID": accountID.uuidString]
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    private func downloadPhoto(urlString: String, for id: UUID) {
        guard let url = URL(string: urlString), Self.isWhatsAppPhotoURL(url),
              let webView = views[id] else { return }
        Task { [weak webView] in
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  let response = response as? HTTPURLResponse,
                  (200..<300).contains(response.statusCode),
                  let finalURL = response.url, Self.isWhatsAppPhotoURL(finalURL),
                  let webView, views[id] === webView else { return }
            savePhoto(data, for: id)
        }
    }

    private static func isWhatsAppPhotoURL(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.port ?? 443 == 443,
              parts.user == nil, parts.password == nil, let host = parts.host?.lowercased() else { return false }
        return host == "whatsapp.com" || host.hasSuffix(".whatsapp.com")
            || host == "whatsapp.net" || host.hasSuffix(".whatsapp.net")
    }

    private func savePhoto(_ data: Data, for id: UUID) {
        let store = AccountStore.shared
        guard data.count <= Self.maxPhotoSize, NSImage(data: data) != nil,
              store.accounts.contains(where: { $0.id == id }),
              !store.sessionsBeingCleared.contains(id),
              (try? data.write(to: AppPaths.photo(id), options: .atomic)) != nil else { return }
        store.markPhoto(id)
    }

    // MARK: - Não lidas / badge

    private func setUnread(_ count: Int, for id: UUID) {
        unread[id] = count
        updateDockBadge()
    }

    private func updateDockBadge() {
        guard !BackgroundNotifications.isWorker else { return }
        let total = unread.values.reduce(0, +)
        NSApplication.shared.dockTile.badgeLabel = total > 0 ? "\(total)" : nil
    }

    private nonisolated static func unreadCount(from title: String) -> Int {
        guard let range = title.range(of: #"\((\d+)\)"#, options: .regularExpression) else { return 0 }
        let digits = title[range].filter { $0.isNumber }
        return Int(digits) ?? 0
    }
}

// MARK: - Scripts injetados

extension WebPool {
    static let visibilityJS = """
    (function(){
      if (window.__mzVis) return; window.__mzVis = true;
      var hidden = false;
      try {
        Object.defineProperty(document, 'hidden', { get: function(){ return hidden; }, configurable: true });
        Object.defineProperty(document, 'visibilityState', { get: function(){ return hidden ? 'hidden' : 'visible'; }, configurable: true });
      } catch(e){}
      document.hasFocus = function(){ return !hidden; };
      window.__mzSetHidden = function(h){
        h = !!h; if (h === hidden) return; hidden = h;
        try { document.dispatchEvent(new Event('visibilitychange')); } catch(e){}
        try { window.dispatchEvent(new Event(h ? 'blur' : 'focus')); } catch(e){}
      };
    })();
    """

    static let notificationJS = """
    (function(){
      if (window.__mzNotif) return; window.__mzNotif = true;
      function send(title, options){
        options = options || {};
        try {
          window.webkit.messageHandlers.notify.postMessage({
            title: String(title || ''), body: String(options.body || ''), tag: String(options.tag || '')
          });
        } catch(e){}
      }
      function MZNotification(title, options){
        send(title, options);
        this.title = title; this.onclick = null;
        this.close = function(){}; this.addEventListener = function(){}; this.removeEventListener = function(){};
      }
      MZNotification.permission = 'granted';
      MZNotification.requestPermission = function(cb){ if (cb) cb('granted'); return Promise.resolve('granted'); };
      try { window.Notification = MZNotification; } catch(e){}
      try {
        if (window.ServiceWorkerRegistration && ServiceWorkerRegistration.prototype) {
          ServiceWorkerRegistration.prototype.showNotification = function(title, options){ send(title, options); return Promise.resolve(); };
        }
      } catch(e){}
    })();
    """

    static let identityJS = #"""
    (function(){
      if (window.__mzIdent) return; window.__mzIdent = true;
      var sentPhoto = false, loadingPhoto = false, sentName = false;
      function post(o){
        try { window.webkit.messageHandlers.identity.postMessage(o); return true; }
        catch(e){ return false; }
      }
      function getPhone(){
        try {
          for (var i=0;i<localStorage.length;i++){
            var k = localStorage.key(i);
            if (k && k.toLowerCase().indexOf('wid') !== -1){
              var v = localStorage.getItem(k) || '';
              var m = v.replace(/[^0-9@:]/g,'');
              if (m.indexOf('@') !== -1) m = m.split('@')[0];
              m = m.split(':')[0];
              if (m.length >= 8) return '+' + m;
            }
          }
        } catch(e){}
        return null;
      }
      var profileSelectors = ['[data-testid="menu-bar-profile"]', '[data-testid="profile-button"]'];
      var labels = ['Perfil','Profile','Your profile','Tú','You','Profil','Votre profil','Vous',
                    'Mein Profil','Meu perfil','个人资料','プロフィール'];
      for (var label of labels){
        profileSelectors.push('[aria-label="'+label+'"]', '[title="'+label+'"]');
      }
      function railAvatar(im){
        if (!im || !im.complete || !im.naturalWidth) return null;
        var r = im.getBoundingClientRect();
        return r.left >= 0 && r.right <= 72 && r.top >= 0 && r.bottom <= window.innerHeight
            && r.width >= 16 && r.width <= 56 && Math.abs(r.width - r.height) <= 4 ? r : null;
      }
      function profileImg(){
        // Prefer WhatsApp's own profile control, never a chat or a navigation icon.
        for (var control of document.querySelectorAll(profileSelectors.join(','))){
          var im = control.matches('img') ? control : control.querySelector('img');
          if (railAvatar(im)) return im;
        }

        // The account button sits at the foot of the narrow navigation rail.
        var avatar = null, lowest = 0;
        for (var im of document.querySelectorAll('button img, [role="button"] img')){
          var r = railAvatar(im);
          if (!r || window.innerHeight - r.bottom > 40 || r.bottom <= lowest) continue;
          var control = im.closest('button, [role="button"]');
          var label = [control.getAttribute('aria-label'), control.title, im.alt,
                       control.textContent].join(' ');
          if (/\bmeta\s*ai\b/i.test(label)) continue;
          avatar = im;
          lowest = r.bottom;
        }
        return avatar;
      }
      async function sendPhoto(im){
        var source = im.currentSrc || im.src;
        if (source.startsWith('https://')){
          sentPhoto = post({photoURL: source});
          return;
        }
        loadingPhoto = true;
        try {
          if (source.startsWith('blob:')){
            var blob = await (await fetch(source)).blob();
            if (blob.size > 1048576) return;
            source = await new Promise(function(resolve, reject){
              var reader = new FileReader();
              reader.onload = function(){ resolve(reader.result); };
              reader.onerror = reject;
              reader.readAsDataURL(blob);
            });
          }
          var data = /^data:image\/(?:jpeg|png|webp|gif);base64,([A-Za-z0-9+/=]+)$/i.exec(source);
          if (data && data[1].length <= 1398104 && profileImg() === im){
            sentPhoto = post({photoData: data[1]});
          }
        } catch(e){} finally { loadingPhoto = false; }
      }
      function tick(){
        if (!sentName){ var p = getPhone(); if (p){ post({name: p}); sentName = true; } }
        if (!sentPhoto && !loadingPhoto){ var im = profileImg(); if (im) sendPhoto(im); }
        if (sentName && sentPhoto){ clearInterval(iv); }
      }
      var iv = setInterval(tick, 3000); tick();
    })();
    """#
}

// MARK: - Origem do WhatsApp Web

enum WhatsAppSite {
    static let url = URL(string: "https://web.whatsapp.com")!

    static func contains(_ url: URL?) -> Bool {
        guard let url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              components.user == nil, components.password == nil else { return false }
        return hasOrigin(scheme: components.scheme, host: components.host, port: components.port ?? 443)
    }

    @MainActor static func contains(_ origin: WKSecurityOrigin) -> Bool {
        hasOrigin(scheme: origin.protocol, host: origin.host, port: origin.port == 0 ? 443 : origin.port)
    }

    @MainActor static func containsMainFrame(_ frame: WKFrameInfo) -> Bool {
        frame.isMainFrame && contains(frame.securityOrigin)
    }

    private static func hasOrigin(scheme: String?, host: String?, port: Int) -> Bool {
        scheme?.lowercased() == "https" && host?.lowercased() == "web.whatsapp.com" && port == 443
    }
}

// MARK: - Ponte JS -> Swift

final class WebBridge: NSObject, WKScriptMessageHandler {
    let accountID: UUID
    init(accountID: UUID) { self.accountID = accountID }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            guard WhatsAppSite.containsMainFrame(message.frameInfo),
                  WhatsAppSite.contains(message.webView?.url) else { return }
            WebPool.shared.handleBridge(name: message.name, body: message.body, accountID: accountID)
        }
    }
}

// MARK: - Delegate de navegação

final class WebNavigator: NSObject, WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard action.targetFrame?.isMainFrame == true,
              !WhatsAppSite.contains(action.request.url) else {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        openClickedLink(action)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        let allowed = !response.isForMainFrame || WhatsAppSite.contains(response.response.url)
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in WebPool.shared.applyVisibility() }
    }

    func webView(_ webView: WKWebView,
                 requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        let allowed = !BackgroundNotifications.isWorker
            && WhatsAppSite.contains(origin) && WhatsAppSite.containsMainFrame(frame)
            && WhatsAppSite.contains(webView.url)
        decisionHandler(allowed ? .prompt : .deny)
    }

    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        openClickedLink(navigationAction)
        return nil
    }

    private func openClickedLink(_ action: WKNavigationAction) {
        guard action.navigationType == .linkActivated,
              WhatsAppSite.containsMainFrame(action.sourceFrame),
              let url = action.request.url, let scheme = url.scheme?.lowercased(),
              ["https", "http", "mailto", "tel"].contains(scheme) else { return }
        NSWorkspace.shared.open(url)
    }
}

// MARK: - Ponte SwiftUI: mostra um WKWebView existente

struct WebContainer: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attachWebView(to: container)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        attachWebView(to: nsView)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        nsView.subviews.forEach { $0.removeFromSuperview() }
    }

    func attachWebView(to container: NSView) {
        guard webView.superview !== container else { return }
        container.subviews.forEach { $0.removeFromSuperview() }
        webView.removeFromSuperview()
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        container.addSubview(webView)
    }
}
