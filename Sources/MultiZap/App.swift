import SwiftUI
import UserNotifications

@main
enum MultiZapMain {
    @MainActor static func main() {
        do {
            let session = try NotificationSession()
            if BackgroundNotifications.isWorker {
                guard try session.claimWebStores(), try !session.interfaceIsRunning() else { return }
                AppDelegate.runInBackground(session: session)
            } else {
                guard try session.claimInterface(), try session.claimWebStores() else { return }
                withExtendedLifetime(session) { MultiZapApp.main() }
            }
        } catch {
            BackgroundNotifications.log.error("Could not open MultiZap sessions: \(error.localizedDescription)")
        }
    }
}

struct MultiZapApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ObservedObject private var store = AccountStore.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .frame(minWidth: 760, minHeight: 520)
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            // Remove "Nova janela" (não faz sentido aqui).
            CommandGroup(replacing: .newItem) {}

            CommandGroup(after: .appTermination) {
                Button("Quitter et arrêter les notifications") { appDelegate.quitWithoutNotifications() }
            }

            CommandMenu("Comptes") {
                Button("Ajouter un compte") { store.add() }
                    .keyboardShortcut("n", modifiers: [.command, .shift])

                Divider()

                Button("Compte suivant") { store.selectNext() }
                    .keyboardShortcut("]", modifiers: [.command, .shift])
                Button("Compte précédent") { store.selectPrevious() }
                    .keyboardShortcut("[", modifiers: [.command, .shift])

                Divider()

                Button("Recharger le compte") { WebPool.shared.reload(store.selectedID) }
                    .keyboardShortcut("r", modifiers: .command)

                Divider()

                // ⌘1…⌘9 trocam de conta direto.
                ForEach(1...9, id: \.self) { n in
                    Button("Aller au compte \(n)") { store.select(index: n - 1) }
                        .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: .command)
                }
            }
        }

        Settings {
            SettingsView()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private var requestedNotifications = false
    private var keepNotificationsOnQuit = true
    private var backgroundSession: NotificationSession?
    private var interfaceCheck: Timer?

    static func runInBackground(session: NotificationSession) {
        let app = NSApplication.shared
        guard app.activationPolicy() == .prohibited || app.setActivationPolicy(.prohibited) else { return }
        let delegate = AppDelegate()
        delegate.backgroundSession = session
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        if let backgroundSession {
            _ = AccountStore.shared
            let check = Timer(timeInterval: 0.5, repeats: true) { _ in
                MainActor.assumeIsolated {
                    if (try? backgroundSession.interfaceIsRunning()) != false {
                        NSApp.terminate(nil)
                    }
                }
            }
            check.tolerance = 0.1
            RunLoop.main.add(check, forMode: .common)
            interfaceCheck = check
            return
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(stopForLogout), name: NSWorkspace.willPowerOffNotification, object: nil
        )
        if let id = BackgroundNotifications.requestedAccountID,
           AccountStore.shared.accounts.contains(where: { $0.id == id }) {
            AccountStore.shared.selectedID = id
        }
        if NSApp.isActive { requestNotifications() }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if backgroundSession == nil { requestNotifications() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        interfaceCheck?.invalidate()
        guard backgroundSession == nil, keepNotificationsOnQuit else { return }
        let store = AccountStore.shared
        guard store.sessionsBeingCleared.isEmpty,
              store.accounts.contains(where: { $0.mode != .manual }) else { return }
        BackgroundNotifications.startWorker()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard backgroundSession != nil else { return true }
        reopenInterface()
        return false
    }

    func quitWithoutNotifications() {
        keepNotificationsOnQuit = false
        NSApp.terminate(self)
    }

    @objc private func stopForLogout(_ notification: Notification) {
        keepNotificationsOnQuit = false
    }

    private func reopenInterface(accountID: UUID? = nil) {
        guard BackgroundNotifications.reopenAfterExit(accountID: accountID) else { return }
        NSApp.terminate(nil)
    }

    private func requestNotifications() {
        guard !requestedNotifications else { return }
        requestedNotifications = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    // Mostra o banner mesmo com o app em primeiro plano.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    // Clicar na notificação abre a conta correspondente.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let idString = response.notification.request.content.userInfo["accountID"] as? String,
           let id = UUID(uuidString: idString) {
            Task { @MainActor in
                if self.backgroundSession != nil {
                    self.reopenInterface(accountID: id)
                } else {
                    AccountStore.shared.selectedID = id
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
        }
        completionHandler()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
