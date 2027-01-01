import AppKit
import Testing
import WebKit
@testable import MultiZap

@Test(arguments: ["labelled", "unlabelled", "blob", "no-photo"])
@MainActor
func usesTheAccountPhotoInsteadOfMetaAI(scenario: String) async throws {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 600), configuration: configuration)

    let result = try await webView.callAsyncJavaScript(
        #"""
        function png(color) {
            const canvas = document.createElement('canvas');
            canvas.width = canvas.height = 2;
            const context = canvas.getContext('2d');
            context.fillStyle = color;
            context.fillRect(0, 0, 2, 2);
            return canvas.toDataURL();
        }

        async function addAvatar(source, left, bottom, label) {
            const button = document.createElement('button');
            button.style.cssText = 'position:absolute;left:' + left + 'px;bottom:' + bottom + 'px;border:0;padding:0';
            if (label) button.setAttribute('aria-label', label);
            const image = new Image(32, 32);
            image.style.display = 'block';
            image.src = source;
            button.append(image);
            document.body.append(button);
            await image.decode();
        }

        const viewport = document.defaultView;
        const photo = png('blue');
        await addAvatar(png('purple'), 18, scenario === 'no-photo' ? 8 : 80, 'Meta AI');
        await addAvatar(png('green'), 160, 8, 'Profil');
        if (scenario !== 'no-photo') {
            const source = scenario === 'blob' ? URL.createObjectURL(await (await fetch(photo)).blob()) : photo;
            const labelled = scenario === 'labelled';
            await addAvatar(source, 18, labelled ? 100 : 8, labelled ? 'Votre profil' : null);
        }

        let received;
        let finish;
        const posted = new Promise(resolve => { finish = resolve; });
        const window = {
            innerHeight: viewport.innerHeight,
            webkit: { messageHandlers: { identity: { postMessage: value => {
                if (value.photoData) { received = value.photoData; finish(received); }
            } } } }
        };
        const setInterval = () => 0;
        const clearInterval = () => {};
        eval(script);
        if (scenario === 'no-photo') return received === undefined;
        const timeout = new Promise(resolve => viewport.setTimeout(resolve, 1000));
        return await Promise.race([posted, timeout]) === photo.split(',')[1];
        """#,
        arguments: ["script": WebPool.identityJS, "scenario": scenario],
        in: nil,
        contentWorld: .page
    )
    #expect(result as? Bool == true)
}
