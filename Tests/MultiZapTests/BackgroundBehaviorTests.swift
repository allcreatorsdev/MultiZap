import AppKit
import Testing
import WebKit
@testable import MultiZap

@Test @MainActor
func backgroundAndInterfaceTakeTurnsUsingTheWebKitStores() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }

    let interface = try NotificationSession(directory: directory)
    do {
        let background = try NotificationSession(directory: directory)
        let backgroundHasWebStores = try background.claimWebStores(timeout: 0)
        try #require(backgroundHasWebStores)
        #expect(try !background.interfaceIsRunning())

        let interfaceHasClaim = try interface.claimInterface()
        try #require(interfaceHasClaim)
        #expect(try background.interfaceIsRunning())
        #expect(try !interface.claimWebStores(timeout: 0))
        withExtendedLifetime(background) {}
    }

    #expect(try interface.claimWebStores(timeout: 0))
}

@Test @MainActor
func onlyTheSelectedWebViewIsAttachedForDrops() {
    let host = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    let first = WKWebView(frame: .zero, configuration: configuration)
    let second = WKWebView(frame: .zero, configuration: configuration)

    WebContainer(webView: first).attachWebView(to: host)
    #expect(host.subviews == [first])

    WebContainer(webView: second).attachWebView(to: host)
    #expect(first.superview == nil)
    #expect(host.subviews == [second])
    #expect(second.registeredDraggedTypes.contains(.png))
}
