import AppKit

extension SteamWebHost {
    /// How long the install wizard may sit on one page before Steam comes
    /// forward; `sevo app install` moves on within two seconds a page.
    static let installWizardPatience: Duration = .seconds(3)

    /// The install wizard moved (``installWizardScript``). It is a modal
    /// inside Steam's main window, so one that holds a page for
    /// ``installWizardPatience`` with that window off screen brings it forward.
    func noteInstallWizard(state: Int, appID: String) {
        installWizardState = state
        installWizardUpdates += 1
        guard state != 0 else { return }
        let update = installWizardUpdates
        Task(name: "Show the install wizard") { [weak self] in
            try? await Task.sleep(for: Self.installWizardPatience)
            guard let self, installWizardUpdates == update, installWizardState != 0 else { return }
            guard !isSteamOnScreen else { return }
            EventLog.shared.log(
                .window,
                "install wizard for app \(appID) waits on page \(state) with Steam off screen; showing Steam",
            )
            // Rebuilding a closed window reloads the page and cancels the
            // wizard, so it is reopened after.
            if desktop == nil, !appID.isEmpty { installWizardToReopen = appID }
            showSteam()
        }
    }

    /// Reopens the wizard a page rebuild cancelled.
    func reopenInstallWizardIfNeeded() {
        guard let appID = installWizardToReopen, let id = Int(appID) else { return }
        installWizardToReopen = nil
        Task(name: "Reopen the install wizard") {
            // The second argument is the client the install is for, "0" being this one.
            _ = await evaluateInContext("\(SteamSurface.Call.openInstallWizard.invocation("[\(id)]", SteamSurface.thisClient)); 'ok'")
            EventLog.shared.log(.window, "install wizard for app \(id) reopened in the Steam window")
        }
    }

    /// Subscribes the context page to Steam's install wizard. Each update carries
    /// the install manager's state (`eInstallState`, 0 when the wizard is closed)
    /// and the app it is installing, and comes back through the popup message
    /// handler as `__installWizard`. Re-registered on reload.
    static let installWizardScript = """
    (function () {
      if (window.__sevoInstallWizard) return "already registered";
      if (!window.SteamClient || !SteamClient.Installs
          || !SteamClient.Installs.RegisterForShowInstallWizard) return "unavailable";
      window.__sevoInstallWizard = true;
      SteamClient.Installs.RegisterForShowInstallWizard(function (info) {
        try {
          window.webkit.messageHandlers.sevoWindow.postMessage({
            fn: "__installWizard",
            args: [info && info.eInstallState || 0, String(info && info.currentAppID || "")],
          });
        } catch (e) {}
      });
      return "registered";
    })()
    """
}
