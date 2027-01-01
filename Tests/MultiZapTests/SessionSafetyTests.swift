import Foundation
import Testing
import WebKit
@testable import MultiZap

@Test(arguments: [
    ("https://web.whatsapp.com/", true),
    ("https://WEB.WHATSAPP.COM:443/", true),
    ("http://web.whatsapp.com/", false),
    ("https://web.whatsapp.com:8443/", false),
    ("https://example.invalid/", false),
    ("https://web.whatsapp.com.example.invalid/", false),
    ("about:blank", false),
])
func checksWhatsAppOrigin(destination: String, allowed: Bool) {
    #expect(WhatsAppSite.contains(URL(string: destination)) == allowed)
}

@Test @MainActor
func clearsTheStoredSessionWithoutChangingTheOtherAccount() async throws {
    let clearedID = UUID()
    let otherID = UUID()
    let cookie = try #require(HTTPCookie(properties: [
        .name: "test-session",
        .value: "dummy",
        .domain: "example.com",
        .originURL: URL(string: "https://example.com")!,
        .path: "/",
        .expires: Date().addingTimeInterval(3_600),
    ]))

    do {
        try await checkSessionStores(clearedID: clearedID, otherID: otherID, cookie: cookie)
    } catch {
        try? await WKWebsiteDataStore.remove(forIdentifier: clearedID)
        try? await WKWebsiteDataStore.remove(forIdentifier: otherID)
        throw error
    }
    try await WKWebsiteDataStore.remove(forIdentifier: clearedID)
    try await WKWebsiteDataStore.remove(forIdentifier: otherID)
}

@MainActor
private func checkSessionStores(clearedID: UUID, otherID: UUID, cookie: HTTPCookie) async throws {
    let clearedStore = WKWebsiteDataStore(forIdentifier: clearedID)
    let otherStore = WKWebsiteDataStore(forIdentifier: otherID)
    for store in [clearedStore, otherStore] {
        await store.httpCookieStore.setCookie(cookie)
        let cookies = await store.httpCookieStore.allCookies()
        try #require(cookies.contains { $0.name == cookie.name })
    }

    await WebPool.clearSessionData(for: clearedID)

    let clearedCookies = await clearedStore.httpCookieStore.allCookies()
    let otherCookies = await otherStore.httpCookieStore.allCookies()
    #expect(clearedCookies.isEmpty)
    #expect(otherCookies.contains { $0.name == cookie.name })
}
