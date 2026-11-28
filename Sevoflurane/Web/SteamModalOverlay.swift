import WebKit

/// Keeps Steam's modal overlay in step with the windows the app tears down.
///
/// A Steam dialog with its own window (`PopupWindow_…`) also pushes an
/// invisible modal into the desktop's modal manager to hold the dimming
/// `FullModalOverlay` up; the overlay goes away only when that modal is
/// removed, which the popup document's `unload` does (`CPopup.OnUnload` runs
/// the modal's `fnOnClose`).
///
/// WebKit delivers no `pagehide` or `unload` on `window.close()`, so the app
/// fires both from the context page, where the popup's `Window` object and
/// Steam's listeners live. This works after the popup's web view is gone,
/// and a second delivery is a no-op.
extension SteamWebHost {
    /// Runs the teardown Steam expects from a closed popup, by name, in the
    /// context page's realm where the listeners live.
    func notifyPopupUnloaded(named name: String) {
        guard !name.isEmpty else { return }
        evaluateInContextPage(Self.popupUnloadScript(popup: name))
    }

    private func evaluateInContextPage(_ script: String) {
        Task(name: "Notify popup unloaded") { [weak self] in
            _ = await self?.evaluateInContext(script)
        }
    }

    private static func popupUnloadScript(popup name: String) -> String {
        """
        (function () {
          try {
            var popups = window.g_PopupManager && window.g_PopupManager.m_mapPopups;
            var entry = popups && popups.get(\(JSLiteral.string(name)));
            var win = entry && entry.m_popup;
            if (!win) return "absent";
            win.dispatchEvent(new win.Event("pagehide"));
            win.dispatchEvent(new win.Event("unload"));
            return "unloaded";
          } catch (e) {
            return "error: " + e;
          }
        })()
        """
    }

}
