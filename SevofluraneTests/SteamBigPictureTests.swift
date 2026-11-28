import AppKit
import Testing
import WebKit
@testable import Sevoflurane

extension AppKitPresentationTests {
    @MainActor
    struct SteamBigPictureTests {
        @Test
        func originalCreationFlagEntersAndLeavesRealFullscreen() async throws {
            let popup = SteamWindow(webView: WKWebView(), role: .auxiliary, name: "",
                size: CGSize(width: 900, height: 600), origin: nil, host: nil)
            popup.adopt(name: "SP BPM_uid0", parameters: "createflags=6292753")
            defer { popup.detach(reason: .pageTeardown) }
            #expect(popup.role == .bigPicture)
            #expect(popup.requestsInitialFullScreen)
            let window = try #require(popup.nsWindow)
            let completed = FullscreenCompletion()
            let entering = NotificationCenter.default.addObserver(forName: NSWindow.willEnterFullScreenNotification,
                object: window, queue: .main) { _ in MainActor.assumeIsolated { completed.windowedFrame = window.frame } }
            let entered = NotificationCenter.default.addObserver(forName: NSWindow.didEnterFullScreenNotification,
                object: window, queue: .main) { _ in MainActor.assumeIsolated { completed.entered = true } }
            let exited = NotificationCenter.default.addObserver(forName: NSWindow.didExitFullScreenNotification,
                object: window, queue: .main) { _ in MainActor.assumeIsolated { completed.exited = true } }
            defer {
                for observer in [entering, entered, exited] { NotificationCenter.default.removeObserver(observer) }
            }
            popup.show(activating: true)
            for _ in 0..<100 {
                if completed.entered { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(completed.entered)
            #expect(window.styleMask.contains(.fullScreen))
            #expect(window.frame == window.screen?.frame)
            // CEF's Window.ToggleFullScreen binding stays the exit operation.
            _ = popup.perform("ToggleFullScreen", [])
            for _ in 0..<100 {
                if completed.exited { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(completed.exited)
            #expect(!window.styleMask.contains(.fullScreen))
            // show() applies desktop placement before AppKit begins the fullscreen transition.
            let original = try #require(completed.windowedFrame)
            #expect(window.frame.size == original.size)
            let pixel = 1 / window.backingScaleFactor
            #expect(abs(window.frame.minX - original.minX) <= pixel)
            #expect(abs(window.frame.minY - original.minY) <= pixel)
        }

        @Test
        func menuPopupUsesItsOriginalDocumentInsideBigPicture() throws {
            let host = SteamWebHost()
            let parent = SteamWindow(webView: SteamWebView(), role: .bigPicture, name: "SP BPM_uid0",
                                    size: CGSize(width: 900, height: 600), origin: nil, host: host)
            host.popups[ObjectIdentifier(parent.webView)] = parent
            parent.realize()
            defer { parent.detach(reason: .pageTeardown) }
            let window = try #require(parent.nsWindow)
            for id in 1...2 {
                let page = SteamWebView()
                let popup = SteamWindow(webView: page, role: .auxiliary, name: "",
                                        size: CGSize(width: 540, height: 700), origin: nil, host: host)
                host.popups[ObjectIdentifier(page)] = popup
                #expect(popup.perform("__embedBrowserView", [parent.name, id]) as? Bool == true)
                #expect(host.window(for: page) == nil)
                #expect(page.window === window)
                #expect(page.isHidden)
                _ = parent.perform("__bv", [id, "bounds", 10, 15, 320, 450])
                _ = parent.perform("__bv", [id, "visible", true])
                #expect(!page.isHidden)
                #expect(page.frame.size == CGSize(width: 320, height: 450))
                _ = parent.perform("__bv", [id, "destroy"])
                #expect(page.superview == nil)
            }
        }

        @Test
        func windowedBigPictureDoesNotAcquireFullscreen() {
            let popup = SteamWindow(webView: WKWebView(), role: .auxiliary, name: "",
                size: CGSize(width: 900, height: 600), origin: nil, host: nil)
            popup.adopt(name: "SP BPM_uid0", parameters: "createflags=6291729")
            defer { popup.detach(reason: .pageTeardown) }
            #expect(!popup.requestsInitialFullScreen)
            #expect(popup.nsWindow?.styleMask.contains(.fullScreen) == false)
        }
    }

    @MainActor
    private final class FullscreenCompletion {
        var windowedFrame: NSRect?
        var entered = false
        var exited = false
    }
}
