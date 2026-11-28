import AppKit
import WebKit

/// One of Steam's windows, hosted in a real `NSWindow`.
///
/// Under CEF each popup Steam opens is an OS window it owns, and
/// `SteamClient.Window` is the binding that drives it — show, hide, move,
/// resize, close. Nothing else in the UI knows how a window is made, so
/// pointing that one namespace at an `NSWindow` is enough to make Steam's own
/// chrome, its context menus, and its window controls work unmodified.
@MainActor
final class SteamWindow: NSObject {
    let webView: WKWebView
    private(set) var role: SteamWindowRole
    private(set) var name: String

    /// Steam asks for this on windows whose close button should park them
    /// rather than end them.
    private var hidesOnClose = false
    private var isClosed = false
    private var desktopShowTask: Task<Void, Never>?
    private var desktopShowWanted = false
    private var desktopShowActivating = false
    private var parkedDesktopContent: NSView?

    var window: NSWindow?
    var usesOriginalGameOverlay: Bool { SteamWindowRole.usesOriginalGameOverlay(popupName: name) }
    var isGamePopup: Bool {
        SteamWindowRole.instanceUID(ofPopupNamed: name) != 0
            && role != .desktop && role != .login && role != .bigPicture && role != .context
    }
    /// The backing window, for app-level policy decisions that must exclude
    /// it (a hiding window still reads as visible for a beat).
    var nsWindow: NSWindow? { window }

    /// The hosting window's AppKit frame, for WebKit's window-frame delegate.
    /// Steam's menu placement flips a flyout upward when `window.screenY` says
    /// there is no room below, and WebKit answers that DOM API with a zero
    /// rect unless the UI delegate supplies the real frame.
    var appKitFrame: CGRect {
        window?.frame ?? .zero
    }

    /// Whether the hosting window is ordered in, for the `/windows` inventory.
    /// A menu counts as visible only when faded in — it stays ordered in for
    /// its whole life at alpha 0.
    var isWindowVisible: Bool {
        if usesOriginalGameOverlay { return false }
        guard let window, window.isVisible else { return false }
        // Menus stay ordered in at alpha 0 so their pages keep rendering;
        // they count as visible only once faded in.
        return !role.keepsPageVisibleWhenHidden || window.alphaValue > 0
    }

    /// Whether an AppKit window is this popup's, for hit-testing an event's
    /// window against the popup inventory.
    func ownsWindow(_ candidate: NSWindow) -> Bool {
        window === candidate
    }

    var requestedSize: CGSize
    var requestedOrigin: CGPoint?
    private var minimumSize: CGSize?
    private var maximumSize: CGSize?
    private(set) var requestsInitialFullScreen = false
    private var enteredInitialFullScreen = false

    /// Regions of the page the user may drag the window by, in web coordinates
    /// with the origin at the top-left of the content. Steam marks them with
    /// `-webkit-app-region: drag`; the desktop chrome script reports them here.
    private var dragRegions: [CGRect] = []
    private var mouseMonitor: Any?
    private var pendingKeyboardPress: (() -> Void)?
    private var keyboardActivationObserver: (any NSObjectProtocol)?
    private var keyboardSwitchObserver: (any NSObjectProtocol)?
    var hasBeenShown = false

    weak var host: SteamWebHost?

    init(
        webView: WKWebView,
        role: SteamWindowRole,
        name: String,
        size: CGSize,
        origin: CGPoint?,
        host: SteamWebHost?,
    ) {
        self.webView = webView
        self.role = role
        self.name = name
        requestedSize = size
        requestedOrigin = origin
        self.host = host
        super.init()
    }

    // MARK: - Window lifecycle

    /// Lets a genuinely on-screen window stop rendering when it is covered.
    /// Deferred until the popup names itself, because until then every page is
    /// an anonymous `about:blank` and the safe default is to keep rendering.
    private func applyOcclusionPolicy() {
        SteamWebHost.setOcclusionDetection(
            role.allowsOcclusionDetection && !isGamePopup && !occlusionDetectionSuspended, on: webView,
        )
    }

    /// While suspended, the page stays visible to WebKit even when the window
    /// is covered. A profile scenario needs its animation frames to keep
    /// coming regardless of what sits in front of the window; nothing else
    /// should ask for this.
    private var occlusionDetectionSuspended = false

    func suspendOcclusionDetection(_ suspended: Bool) {
        occlusionDetectionSuspended = suspended
        applyOcclusionPolicy()
    }

    /// Builds the `NSWindow` for this popup's role.
    ///
    /// The window starts hidden: Steam renders into a popup only after it is
    /// told the popup exists, and asks for it to be shown afterwards with
    /// `ShowWindow` or `BringToFront`. Creating it visible would flash an empty
    /// frame before the UI paints.
    func realize() {
        guard window == nil, role != .context else { return }
        guard !usesOriginalGameOverlay else { return }

        if role == .toast { host?.refreshToastViewport() }
        let content = NSRect(origin: .zero, size: requestedSize)
        let window = makeWindow(content: content)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        // Steam's window model is the one that decides what exists: every
        // window here is rebuilt from the page that opened it, so AppKit's
        // own restoration has nothing to put back.
        window.isRestorable = false
        applyRoleChrome(to: window)
        window.contentView = makeContentView(content: content)
        if role.hasNativeFrame, role != .desktop, role != .bigPicture,
           let contentView = window.contentView {
            contentView.addSubview(SteamWindowControls(window: window, content: contentView))
        }

        if let minimumSize { window.contentMinSize = minimumSize }
        if let maximumSize { window.contentMaxSize = maximumSize }
        place(window)
        self.window = window
        host?.applyNativeDialogModal(to: window)
        if role != .toast {
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                let handled = MainActor.assumeIsolated {
                    guard let self else { return false }
                    guard event.window === self.window else {
                        if event.type == .leftMouseDown { self.cancelPendingKeyboardPress() }
                        return false
                    }
                    if self.role == .menu, event.type == .leftMouseUp {
                        DispatchQueue.main.async { [weak self] in self?.clearMenuHover() }
                        return false
                    }
                    guard event.type == .leftMouseDown else { return false }
                    self.takeKeyboardForUserPress(event)
                    return self.handleTitleStripMouseDown(event)
                }
                return handled ? nil : event
            }
        }
        if role.keepsPageVisibleWhenHidden {
            // Transient popups stay rendered at alpha 0 until Steam shows them.
            window.orderFront(nil)
        } else if role == .toast {
            placeToast(window)
        }
    }

    /// The bare `NSWindow` for this popup's role, before any dressing.
    private func makeWindow(content: NSRect) -> NSWindow {
        if role == .toast {
            return SteamToastPanel(contentRect: content, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        }
        var style: NSWindow.StyleMask = role.hasNativeFrame ? [.titled, .closable, .miniaturizable, .resizable] : [.borderless]
        if role.hasNativeFrame, role != .bigPicture { style.insert(.fullSizeContentView) }
        if role.isPanel || isGamePopup {
            style.insert(.nonactivatingPanel)
            return SteamPanel(contentRect: content, styleMask: style)
        }
        return NSWindow(contentRect: content, styleMask: style, backing: .buffered, defer: false)
    }

    /// The view the page is hosted in.
    private func makeContentView(content: NSRect) -> NSView {
        let container = SteamContentView(frame: content)
        container.owner = self
        // Every window relays: WKWebView's own tracking is key-window gated,
        // and with menus taking key, the desktop needs relayed hover exactly
        // when a menu is up — that is what keeps its mouse-out logic (menu
        // dismissal) alive.
        container.relaysHover = true
        if role.hasNativeFrame, role != .desktop, role != .bigPicture {
            webView.usePageIntegratedTitlebar()
        }
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        container.addSubview(webView)
        return container
    }

    /// Keeps an auxiliary window's title in step with its page.
    var titleObservation: NSKeyValueObservation?

    // swiftlint:disable cyclomatic_complexity function_body_length
    /// Answers one `SteamClient.Window` call. The return value crosses back to
    /// the page as the resolution of the promise the UI is awaiting, so it must
    /// stay JSON-representable.
    ///
    /// One case per call the shim routes here — the switch's size mirrors
    /// Steam's API surface, not tangled logic, so the complexity metrics are
    /// silenced rather than the switch split along artificial lines.
    func perform(_ function: String, _ args: [Any]) -> Any? {
        switch function {
        case "ShowWindow", "SetKeyFocus", "MarkLastFocused", "SetForegroundWindow":
            show(activating: true)
        case "BringToFront":
            // The argument is Steam's k_EWindowBringToFront* enum.
            // `k_EWindowBringToFrontWithoutForcingOS` is 2 — the bundle's
            // popup portal passes it for `bNoFocusWhenShown` windows (the
            // hover supernavs), and giving those key focus blurs the desktop,
            // whose blur handler dismisses the menu 30ms after it opens.
            show(activating: (args.first as? NSNumber)?.intValue != 2)
        case "HideWindow":
            hide()
        case "Close":
            close()
        case "Minimize":
            // Steam minimizes the chat it just opened for a message so it
            // flashes in the taskbar; miniaturizing a window that was never
            // shown would put a phantom in the Dock instead.
            window?.miniaturize(nil)
        case "ToggleMaximize":
            window?.zoom(nil)
        case "ToggleFullScreen":
            window?.toggleFullScreen(nil)
        case "MoveTo", "MoveToLocation":
            // A third argument carries the target monitor's scale factor,
            // because on Windows these are physical pixels. AppKit points are
            // already the page's own units, so it is dropped.
            // A dialog's place is the app's: Steam would put it bottom-left.
            if !ownsScreenPlacement, role != .gameOverlay, role != .dialog,
               let point = geometry(args, at: 0 ..< 2, from: function) {
                moveTo(x: Self.clampedOffset(point[0]), y: Self.clampedOffset(point[1]))
            }
        case "ResizeTo":
            // Steam resizes the overlay to the whole screen; it follows the
            // game's frame instead (`setOverlayActive`).
            if role != .gameOverlay, let size = geometry(args, at: 0 ..< 2, from: function) {
                let size = Self.clampedSize(width: size[0], height: size[1])
                resizeTo(width: size.width, height: size.height)
            }
        case "PositionWindowRelative":
            if !ownsScreenPlacement, role != .gameOverlay, let frame = geometry(args, at: 1 ..< 5, from: function) {
                let size = Self.clampedSize(width: frame[2], height: frame[3])
                positionRelative(
                    toWindowNamed: string(args, 0),
                    x: Self.clampedOffset(frame[0]),
                    y: Self.clampedOffset(frame[1]),
                    width: size.width,
                    height: size.height,
                )
            }
        case "SetMinSize":
            if let size = geometry(args, at: 0 ..< 2, from: function) {
                minimumSize = Self.clampedSize(width: size[0], height: size[1])
                window?.contentMinSize = minimumSize ?? .zero
            }
        case "SetMaxSize":
            if let size = geometry(args, at: 0 ..< 2, from: function) {
                maximumSize = Self.clampedSize(width: size[0], height: size[1])
                window?.contentMaxSize = maximumSize ?? .zero
            }
        case "SetHideOnClose":
            hidesOnClose = args.first as? Bool ?? false
        case "SetWindowFlashing":
            if args.first as? Bool ?? false {
                NSApp.requestUserAttention(.informationalRequest)
            }
        case "IsWindowMinimized":
            return window?.isMiniaturized ?? false
        case "IsWindowMaximized":
            return window?.isZoomed ?? false
        case "GetWindowDimensions", "GetWindowDetails":
            return dimensions()
        case "GetDefaultMonitorDimensions":
            return monitorDimensions()
        case "GetMousePositionDetails":
            let point = SteamScreenSpace.steamMouseLocation
            return ["x": point.x, "y": point.y]
        case "DefaultMonitorHasFullscreenWindow":
            return false
        case "GetWindowRestoreDetails":
            // Steam treats this as an opaque token and hands it back to
            // `PositionWindowRelative` to say *which* window a menu is being
            // placed against, so the name is what it needs to carry. Restoring
            // geometry from it is AppKit's job, through frame autosave.
            return name
        case "__adopt":
            adopt(name: string(args, 0), parameters: string(args, 1))
        case "__dragRegions":
            dragRegions = rects(args.first)
        case "__openLocalDirectory":
            // "Browse local files" and friends. Routed here by the shim; the
            // client's own handler would open Wine's explorer.exe.
            if let target = SteamBottle.macURL(fromWindowsPath: string(args, 0)) {
                Self.reveal(target)
            }
        case "__browseScreenshots":
            // Steam's own handler opens the bottle's explorer.exe. The first
            // argument is the game id in both routes; the screenshot handle
            // the app menu passes with it names a file, and the folder is
            // what "show on disk" means.
            if let folder = SteamBottle.screenshots(forApp: string(args, 0)) {
                Self.reveal(folder)
            }
        case "__openSoundSettings":
            // The bottle's microphone panel configures a Wine device nobody
            // speaks into; the input this app records from is the Mac's.
            if let panel = URL(
                string: "x-apple.systempreferences:com.apple.Sound-Settings.extension",
            ) {
                NSWorkspace.shared.open(panel)
            }
        case "__openFileDialog":
            return openFileDialog(options: args.first as? [String: Any] ?? [:])
        case "__paste":
            window?.makeKeyAndOrderFront(nil)
            window?.makeFirstResponder(webView)
            NSApp.sendAction(Selector(("paste:")), to: nil, from: webView)
        case "__download":
            SteamDownloads.shared.start(string(args, 0), in: webView)
        case "__pendingUpload":
            if let url = SteamBottle.macURL(fromWindowsPath: string(args, 1)),
               FileManager.default.fileExists(atPath: url.path) {
                pendingUpload = (string(args, 0), url)
                return true
            }
            return false
        case "__openClientURL":
            if let url = URL(string: string(args, 0)) {
                host?.openClientURL(url, externally: args.count > 2 && (args[2] as? Bool == true))
            }
        case "__openExternalURL":
            if let url = URL(string: string(args, 0)),
               url.scheme == "http" || url.scheme == "https" {
                NSWorkspace.shared.open(url)
            }
        case "__playMacBuild":
            // The compat strip's "Play in Steam for Mac".
            if let appID = Int(string(args, 0)) {
                MacBuildHandoff.playMacBuild(appID: appID)
            }
        case "__unreadChats":
            // Tapped out of Steam's own unread-count post to the client
            // (the shim's NATIVE_TAPS).
            host?.noteUnreadChats((args.first as? NSNumber)?.intValue ?? 0)
        case "__gameAction":
            // The context page's game-action subscription reporting launch
            // progress (SteamWebHost.gameActionScript).
            host?.noteGameAction(
                phase: string(args, 0),
                appID: string(args, 1),
                task: string(args, 2),
                actionID: string(args, 3),
            )
        case "__steamCallFailure":
            // A SteamClient call the client refused, from its console
            // (SteamWebHost.callFailureScript).
            host?.noteSteamCallFailure(string(args, 0))
        case "__installWizard":
            // The context page's install-wizard subscription
            // (SteamWebHost.installWizardScript): its state and app id.
            host?.noteInstallWizard(
                state: (args.first as? NSNumber)?.intValue ?? 0,
                appID: string(args, 1),
            )
        case "__jsError":
            // A page-side error the shim's guard caught — the stack Steam's
            // own error boundary swallows. Diagnostic for the intermittent
            // library crash; goes to the event log a bug report attaches.
            host?.notePageError(string(args, 0))
        case "__embedBrowserView":
            guard name.isEmpty, let host, let id = args.last as? Int, id > 0,
                  let parent = host.popups.values.first(where: { $0.name == self.string(args, 0) && $0 !== self }),
                  !parent.usesOriginalGameOverlay,
                  let container = parent.parkedDesktopContent ?? parent.window?.contentView
            else { return false }
            // If the delayed orphan fallback ran first, release its unused frame.
            if let window {
                if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor); self.mouseMonitor = nil }
                window.delegate = nil
                window.close()
                self.window = nil
            }
            parent.browserViews[id]?.destroy()
            parent.browserViews[id] = BrowserViewChild(popup: webView, id: id, container: container,
                                                       hostPage: parent.webView, host: host)
            host.popups.removeValue(forKey: ObjectIdentifier(webView))
            return true
        case "__bv":
            // An identity, not a measurement — read as an integer so a stray
            // `NaN` cannot trap `Int(_:)` on the way in.
            performBrowserView(
                id: (args.first as? NSNumber)?.intValue ?? 0,
                method: string(args, 1),
                args: Array(args.dropFirst(2)),
            )
        default:
            // The rest of the namespace is window-manager plumbing with no
            // AppKit counterpart (compositing mode, gamepad display scale, VR
            // overlays). The UI calls them unconditionally.
            break
        }
        return nil
    }

    // swiftlint:enable cyclomatic_complexity function_body_length

    // MARK: - Adoption

    /// Applies the identity Steam gave the popup, which only reaches us once
    /// `window.open` has returned to the shim.
    ///
    /// `parameters` is the query of the `about:blank?…` URL the popup manager
    /// opens; it carries the size limits and creation flags that the standard
    /// window-features string has no room for.
    func adopt(name: String, parameters: String) {
        guard window == nil else {
            // The 400ms orphan fallback won the race against Steam's real
            // adoption: the window is built, but the identity should still
            // land — the name is what `/windows` and menu parent lookups key
            // on.
            if self.name.isEmpty, !name.isEmpty {
                self.name = name
                role = SteamWindowRole(popupName: name)
                if usesOriginalGameOverlay {
                    window?.ignoresMouseEvents = true
                    window?.orderOut(nil)
                }
                EventLog.shared.log(.window, "late adoption: orphan popup is \(name)")
            }
            return
        }
        if !name.isEmpty {
            self.name = name
            role = SteamWindowRole(popupName: name)
            applyOcclusionPolicy()
        } else {
            EventLog.shared.log(
                .window,
                "adopting orphan popup (\(Int(requestedSize.width))×\(Int(requestedSize.height)))",
            )
        }
        let query = URLComponents(string: "about:blank?" + parameters)?
            .queryItems ?? []
        /// `Double("nan")` and `Double("inf")` both parse, and these values
        /// become window sizes — the same trap as the shim's numbers.
        func value(_ key: String) -> CGFloat? {
            guard let raw = query.first(where: { $0.name == key })?.value,
                  let number = Double(raw), number.isFinite else { return nil }
            return CGFloat(number)
        }
        if let width = value("minwidth"), let height = value("minheight") {
            minimumSize = CGSize(width: width, height: height)
        }
        if let width = value("maxwidth"), let height = value("maxheight") {
            maximumSize = CGSize(width: width, height: height)
        }

        // Steam's eHTMLPopupWindowCreationFlags::FullScreen is 1 << 10.
        // Big Picture omits it when its original WindowedMode setting is on.
        let flags = query.first(where: { $0.name == "createflags" })?.value.flatMap { UInt64($0) } ?? 0
        requestsInitialFullScreen = flags & (1 << 10) != 0
        realize()
        host?.windowDidAdopt(self)
    }

    // MARK: - Visibility

    /// Whether a Steam-driven show of the login window arrived while the host
    /// was deferring it (the onboarding wizard still up, or sign-in skipped).
    /// The window is built and ready; ``SteamWebHost/releaseWindowHold()``
    /// replays the show.
    private(set) var showWasDeferredByHold = false

    func show(
        activating: Bool,
        placeOnDesktop: @escaping @MainActor (NSWindow) async -> Bool = DesktopSpacePlacement.place,
    ) {
        guard !usesOriginalGameOverlay else { return }
        if role.hasNativeFrame, !role.isPanel,
           !(role == .login && host?.defersLoginWindow == true),
           host?.clientIsStopping != true,
           NSApp.activationPolicy() != .regular {
            // Let the regular-app promotion reach the window server before
            // creating/ordering a primary window. Accessory windows can
            // otherwise first appear over the frontmost fullscreen app.
            ActivationPolicy.becomeRegular()
            DispatchQueue.main.async { [weak self] in
                self?.show(activating: activating, placeOnDesktop: placeOnDesktop)
            }
            return
        }
        realize()
        host?.noteWindowWillShow(self)
        // The context page renders in the background; user-facing pages show below.
        guard role.isShowable else { return }
        guard let window else { return }
        if role == .toast {
            if requestedOrigin == nil { placeToast(window) }
            window.orderFrontRegardless()
            return
        }
        if role == .login, host?.defersLoginWindow == true {
            showWasDeferredByHold = true
            return
        }
        showWasDeferredByHold = false
        if host?.clientIsStopping == true, role != .dialog {
            // The client on its way out asks for its windows once more; the
            // library coming forward and taking key is not how a quit should
            // look. What is already on screen stays; nothing new comes up.
            return
        }
        if let parkedDesktopContent {
            window.contentView = parkedDesktopContent
            self.parkedDesktopContent = nil
        }
        prepareOpeningPlacement()
        if role.hasNativeFrame {
            desktopShowWanted = true
            desktopShowActivating = desktopShowActivating || activating
                || (!window.isVisible && host?.clientIsStopping != true)
            guard desktopShowTask == nil else { return }
            desktopShowTask = Task { [weak self, weak window] in
                guard let self, let window else { return }
                let placed = await placeOnDesktop(window)
                desktopShowTask = nil
                let requested = desktopShowWanted
                let activate = desktopShowActivating
                desktopShowWanted = false
                desktopShowActivating = false
                guard placed, requested, !isClosed, self.window === window else { return }
                completeShow(window, activating: activate)
            }
            return
        }
        completeShow(window, activating: activating)
    }

    private func completeShow(_ window: NSWindow, activating: Bool) {
        let becameRegular = !window.styleMask.contains(.nonactivatingPanel) && NSApp.activationPolicy() != .regular
        if becameRegular {
            NSApp.setActivationPolicy(.regular)
        }
        if role == .menu {
            // Install native DOM tracking before a click can make this panel
            // key and AppKit stops relaying its hover events.
            webView.evaluateJavaScript(Self.controlledMenuHoverScript)
        }
        if role.keepsPageVisibleWhenHidden {
            window.alphaValue = 1
            window.ignoresMouseEvents = false
        }
        // A hover opening must not blur the friends window that owns its target.
        guard activating, role != .hover else {
            window.orderFront(nil)
            attachDialogToDesktop()
            enterInitialFullScreenIfRequested(window)
            return
        }
        attachDialogToDesktop()
        if becameRegular {
            // Promotion from `.accessory` only takes effect once the run loop
            // turns. Activating in the same pass is swallowed: the window
            // comes up behind whatever was frontmost, and clicking it does
            // nothing because as far as the window
            // server is concerned the app still isn't one that activates —
            // only a Cmd-Tab away and back fixes it.
            DispatchQueue.main.async { [weak self] in self?.activate(window) }
        } else {
            activate(window)
        }
    }

    /// A physical press must acquire keyboard ownership too. An activation
    /// requested while a popup is being built can be declined by macOS; a
    /// visible window alone does not prove where subsequent typing will go.
    func takeKeyboardForUserPress(_ event: NSEvent, activation: Activation = Activation()) {
        guard let window, event.window === window,
              window.alphaValue > 0, role != .menu, role != .toast else { return }
        cancelPendingKeyboardPress()
        let panel = window.styleMask.contains(.nonactivatingPanel)
        pendingKeyboardPress = { [weak self, weak window] in
            guard let self, let window, self.window === window,
                  window.isVisible, window.alphaValue > 0, panel || activation.appIsActive else { return }
            self.cancelPendingKeyboardPress()
            // Raise only the clicked window. activateAllWindows can raise the
            // ordered-but-transparent menu panels and lose the selected key.
            window.makeKeyAndOrderFront(nil)
            self.ensureWebKeyboardResponder()
            EventLog.shared.log(.window, "keyboard press: \(self.name), appActive=\(NSApp.isActive), key=\(window.isKeyWindow), responder=\(window.firstResponder.map { String(describing: type(of: $0)) } ?? "none")")
        }
        if panel || activation.appIsActive {
            pendingKeyboardPress?()
            return
        }
        // Even a regular app activates asynchronously. The old code delayed
        // only accessory -> regular promotion, then lost ordinary first clicks.
        keyboardActivationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: NSApp, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.pendingKeyboardPress?() }
        }
        keyboardSwitchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let activatedPID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                guard let activatedPID, activatedPID != ProcessInfo.processInfo.processIdentifier else { return }
                self?.cancelPendingKeyboardPress()
            }
        }
        activation.claimRight()
        // Activation may complete in the same call, or AppKit may deliver it
        // after dispatching this physical event. No click is replayed to Steam.
        pendingKeyboardPress?()
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated { self?.pendingKeyboardPress?() }
        }
    }

    func cancelPendingKeyboardPress() {
        pendingKeyboardPress = nil
        if let keyboardActivationObserver {
            NotificationCenter.default.removeObserver(keyboardActivationObserver)
            self.keyboardActivationObserver = nil
        }
        if let keyboardSwitchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(keyboardSwitchObserver)
            self.keyboardSwitchObserver = nil
        }
    }

    func ensureWebKeyboardResponder() {
        guard let window else { return }
        if window.firstResponder == nil || window.firstResponder === window || window.firstResponder === window.contentView {
            window.makeFirstResponder(webView)
        }
    }

    /// Brings the app and this window forward.
    private func activate(_ window: NSWindow) {
        if role.hasNativeFrame || !window.styleMask.contains(.nonactivatingPanel) {
            Activation().bringAppForward()
        }
        window.makeKeyAndOrderFront(nil)
        enterInitialFullScreenIfRequested(window)
        // Until the web view is first responder, AppKit routes mouse-moved
        // events elsewhere and the page sees no hover — the "menus only
        // react after one click inside" symptom.
        if role.hasNativeFrame { ensureWebKeyboardResponder() }
    }

    /// Translate the original popup creation flag once the window is shown.
    /// Steam owns the mode switch and popup teardown; this only supplies the
    /// native fullscreen operation that CEF normally performs for that flag.
    private func enterInitialFullScreenIfRequested(_ window: NSWindow) {
        guard requestsInitialFullScreen, !enteredInitialFullScreen else { return }
        enteredInitialFullScreen = true
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, !self.isClosed, window.isVisible,
                  !window.styleMask.contains(.fullScreen) else { return }
            window.toggleFullScreen(nil)
        }
    }

    /// Puts the window away. A menu fades to nothing instead of ordering out:
    /// its page must stay `document.visibilityState == "visible"`, because
    /// Steam's popup state is synced to DOM visibility and the ~100ms gap
    /// between `orderFront` and WebKit marking the page visible reads as "the
    /// menu failed to appear" — the state flips back and a 30ms-delayed
    /// effect hides the window. That loop was the supernav blink.
    private func hide() {
        desktopShowWanted = false
        desktopShowActivating = false
        savePlacement()
        if role == .menu { clearMenuHover() }
        hasBeenShown = false
        showWasDeferredByHold = false
        guard let window else { return }
        if role.keepsPageVisibleWhenHidden {
            if window.isKeyWindow { window.resignKey() }
            // Fading instead of ordering out preserves the menu page's
            // visibility state until Steam shows it again.
            window.alphaValue = 0
            window.ignoresMouseEvents = true
        } else {
            window.parent?.removeChildWindow(window)
            window.orderOut(nil)
        }
        host?.windowDidHide(self)
    }

    /// Hides a menu the way Steam hides one itself: through the menu instance
    /// this popup renders for. The instance's owner window draws a full-size
    /// `ContextMenuMouseOverlay` for as long as it counts the menu as active;
    /// closing the popup from this side leaves that overlay up, and every
    /// click in the owner window dies on it. Answers whether an instance was
    /// found to hide.
    func hideThroughSteam() async -> Bool {
        let script = """
        (function () {
          var el = document.querySelector('div[tabindex="0"]') || document.body;
          var key = Object.keys(el).filter(function (k) {
            return k.indexOf("__reactFiber") === 0;
          })[0];
          var node = key ? el[key] : null;
          for (var i = 0; node && i < 12; i++) {
            var props = node.memoizedProps;
            if (props && props.instance && typeof props.instance.Hide === "function") {
              props.instance.Hide();
              return true;
            }
            node = node.return;
          }
          return false;
        })()
        """
        return await ((try? webView.evaluateJavaScript(script)) as? Bool) ?? false
    }

    /// Ends the popup from our side. Closing the `NSWindow` alone would leave
    /// Steam's popup manager holding a window it still believes is open, so the
    /// browsing context is closed too and the page's own teardown follows.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        webView.evaluateJavaScript("window.close()")
        detach(reason: .steamClosedIt)
    }

    private var pendingUpload: (token: String, url: URL)?

    func takePendingUpload() async -> URL? {
        guard let pending = pendingUpload else { return nil }
        let selector = "input[type=file][accept=" + JSLiteral.string(".valvefile" + pending.token) + "]"
        let matches = try? await webView.evaluateJavaScript("!!document.querySelector(\(JSLiteral.string(selector)))")
        guard matches as? Bool == true else { return nil }
        pendingUpload = nil
        return pending.url
    }

    /// Steam's file picker, as an `NSOpenPanel`.
    ///
    /// Runs modally, which is what the caller expects: the client's own dialog
    /// blocks the call until the user answers, and the awaiting UI treats a
    /// cancel as `EResult.Cancelled` (25) rather than an empty path — an empty
    /// one would be taken for a real answer and added as a shortcut.
    private func openFileDialog(options: [String: Any]) -> Any? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = options["bChooseDirectory"] as? Bool ?? false
        panel.canChooseFiles = !panel.canChooseDirectories
        panel.allowsMultipleSelection = false
        if let title = options["strTitle"] as? String { panel.message = title }
        if let initial = options["strInitialFile"] as? String,
           let url = SteamBottle.macURL(fromWindowsPath: initial) {
            panel.directoryURL = url.hasDirectoryPath ? url : url.deletingLastPathComponent()
        }
        guard panel.runModal() == .OK, let chosen = panel.url else {
            return ["__sevoReject": ["result": 25]]
        }
        return SteamBottle.windowsPath(for: chosen)
    }

    // MARK: - Browser views

    /// Steam's embedded web content (store, community, profile), which CEF
    /// renders as a native child browser positioned over a placeholder in the
    /// page. Here each one is a child web view over the window's own web view,
    /// placed by the same bounds Steam computes.
    private var browserViews: [Int: BrowserViewChild] = [:]

    /// Whether the desktop's native Store BrowserView has reached a settled
    /// visible state. This is deliberately a WebKit lifecycle signal rather
    /// than a Steam DOM selector, which changes frequently across Steam UI
    /// releases.
    var hasSettledStoreBrowserView: Bool {
        browserViews.values.contains {
            $0.isSettledAndVisible && $0.loadedHost?.contains("store.steampowered.com") == true
        }
    }

    /// Runs `script` in this window's embedded store pages.
    func evaluateOnStorePages(_ script: String) {
        for view in browserViews.values {
            view.evaluateOnStore(script)
        }
    }

    /// Puts `stylesheet` on this window's embedded web pages, or takes the
    /// custom style off them for `nil`.
    func styleWebPages(with stylesheet: String?) {
        for view in browserViews.values {
            view.setUserStylesheet(stylesheet)
        }
    }

    var browserViewStatuses: [BrowserViewChild.Status] {
        browserViews.values.map(\.status).sorted { $0.id < $1.id }
    }

    private func performBrowserView(id: Int, method: String, args: [Any]) {
        if method == "create" {
            guard let host, let container = parkedDesktopContent ?? window?.contentView else { return }
            browserViews[id]?.destroy()
            browserViews[id] = BrowserViewChild(
                id: id,
                container: container,
                hostPage: webView,
                host: host,
            )
            // Steam is about to load a web property into this view; mirror
            // the client's session first so it paints signed in.
            WebSessionCookies.refresh()
            return
        }
        guard let view = browserViews[id] else { return }
        switch method {
        case "load":
            let url = string(args, 0)
            Task {
                await WebSessionCookies.settled()
                view.load(url)
            }
        case "bounds":
            // A browser view's frame reaches AppKit too, by way of `NSView`.
            if let bounds = geometry(args, at: 0 ..< 4, from: "browser view bounds") {
                view.setBounds(
                    x: bounds[0], y: bounds[1], width: bounds[2], height: bounds[3],
                )
            }
        case "visible":
            view.setVisible(args.first as? Bool ?? false)
        case "reload":
            view.webView.reload()
        case "back":
            view.webView.goBack()
        case "forward":
            view.webView.goForward()
        case "focus":
            window?.makeFirstResponder(view.webView)
        case "postMessage":
            view.postMessage(type: string(args, 0), dataJSON: string(args, 1))
        case "paste":
            window?.makeKeyAndOrderFront(nil)
            window?.makeFirstResponder(view.webView)
            NSApp.sendAction(Selector(("paste:")), to: nil, from: view.webView)
        case "find":
            view.find(string(args, 0), again: args.count > 1 && args[1] as? Bool == true,
                      backwards: args.count > 2 && args[2] as? Bool == true)
        case "stopFind":
            view.stopFinding()
        case "dialogResponse":
            view.respondToJavaScriptDialog(args.first as? Bool ?? false)
        case "destroy":
            view.destroy()
            browserViews.removeValue(forKey: id)
        default:
            break
        }
    }

    /// Why a popup stopped existing.
    ///
    /// Steam learns a popup is gone from its document's `unload`, and the app
    /// fires that itself (``SteamWebHost/notifyPopupUnloaded(named:)``). It is
    /// owed for a popup whose own document went away while the context page
    /// lives on, and it is poison for one that went because the page under it
    /// is being torn down: the listeners go with the page, and running
    /// `CPopup.OnClose` anyway tells Steam the user closed that window — which
    /// for `SP DesktopLoginWindow` means quit.
    enum DetachReason: Equatable {
        /// The popup's own document went away while the context page lives on:
        /// Steam closed it, or the user did through its close button.
        case steamClosedIt
        /// The context page under the popup is being reloaded or rebuilt.
        case pageTeardown
        /// The app is on its way out.
        case appQuitting
    }

    /// Remove the old page from the screen before disposing its WebKit views.
    /// A session reload can otherwise hold the login window on screen while
    /// several embedded web processes are being detached on the main thread.
    func concealForPageTeardown() {
        desktopShowWanted = false
        desktopShowActivating = false
        cancelPendingKeyboardPress()
        window?.ignoresMouseEvents = true
        window?.orderOut(nil)
    }

    /// Drops the window and the page without asking the page to close itself.
    /// Used when WebKit has already closed the browsing context.
    func detach(reason: DetachReason) {
        desktopShowWanted = false
        desktopShowActivating = false
        cancelPendingKeyboardPress()
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
        isClosed = true
        for view in browserViews.values {
            view.destroy()
        }
        browserViews.removeAll()
        webView.removeFromSuperview()
        parkedDesktopContent = nil
        if let window {
            window.delegate = nil
            window.parent?.removeChildWindow(window)
            window.orderOut(nil)
            window.close()
        }
        window = nil
        host?.windowDidClose(self, reason: reason)
    }

    /// Tells the popup its frame changed. Steam's popup manager listens for
    /// these on its own window, exactly as CEF posts them.
    private func notifyPage(_ message: String) {
        webView.evaluateJavaScript("window.postMessage('\(message)', '*')")
    }

    /// The unified toolbar can consume a title-strip click before content-view
    /// hit-testing. Route only the desktop’s declared blank strip before that.
    func handleTitleStripMouseDown(_ event: NSEvent) -> Bool {
        guard role == .desktop, let window, event.window === window,
              let content = window.contentView,
              isDragRegion(contentPoint: content.convert(event.locationInWindow, from: nil), contentHeight: content.bounds.height)
        else { return false }
        if event.clickCount == 2 {
            EventLog.shared.log(.window, "desktop title strip: maximize")
            window.zoom(nil)
        } else {
            EventLog.shared.log(.window, "desktop title strip: drag")
            window.performDrag(with: event)
        }
        return true
    }

    /// Whether a point in the window's content view sits in a region the page
    /// declared draggable.
    func isDragRegion(contentPoint: NSPoint, contentHeight: CGFloat) -> Bool {
        let webPoint = CGPoint(x: contentPoint.x, y: contentHeight - contentPoint.y)
        return dragRegions.contains { $0.contains(webPoint) }
    }

    // MARK: - Argument decoding

    /// The named arguments as numbers AppKit can be given, or `nil` when any
    /// of them is not.
    ///
    /// JavaScript numbers are doubles, so `NaN` and `Infinity` cross the shim
    /// through `NSNumber` intact — and Steam produces them: a menu placed
    /// against a window that has gone computes `menuLeft - parent.screenX`
    /// against `undefined`. `-[NSWindow _reallySetFrame:]` *raises* on a
    /// non-finite frame rather than ignoring it, and that exception unwinds
    /// out of the Swift concurrency frame this shim call arrives on, which
    /// skips the pop of the thread's executor-tracking record. The app then
    /// segfaults on the next `@MainActor` isolation check — a different stack,
    /// in WebKit, hours later. So a bad number is refused here, where the
    /// blame still reads.
    private func geometry(
        _ args: [Any], at indices: Range<Int>, from function: String,
    ) -> [CGFloat]? {
        var values: [CGFloat] = []
        for index in indices {
            guard index < args.count,
                  let raw = args[index] as? NSNumber,
                  CGFloat(raw.doubleValue).isFinite
            else {
                EventLog.shared.log(
                    .window,
                    "ignoring \(function) for \(name.isEmpty ? "an unnamed popup" : name): "
                        + "argument \(index) is not a finite number",
                )
                return nil
            }
            values.append(CGFloat(raw.doubleValue))
        }
        return values
    }

    private func string(_ args: [Any], _ index: Int) -> String {
        guard index < args.count else { return "" }
        return args[index] as? String ?? ""
    }

    private func rects(_ value: Any?) -> [CGRect] {
        guard let raw = value as? [[NSNumber]] else { return [] }
        return raw.compactMap { numbers in
            guard numbers.count == 4 else { return nil }
            return CGRect(
                x: numbers[0].doubleValue,
                y: numbers[1].doubleValue,
                width: numbers[2].doubleValue,
                height: numbers[3].doubleValue,
            )
        }
    }
}

// MARK: - Local folders

extension SteamWindow {
    /// How a path the page names is shown in the Finder.
    nonisolated enum Reveal: Equatable, Sendable {
        /// A plain folder, opened as a Finder window.
        case open(URL)
        /// A file or a package, selected in its enclosing folder. Opening one
        /// would launch it: an app, a script, a document's handler.
        case select(URL)
    }

    /// The Finder action for `url`, judged on the file system as it stands.
    nonisolated static func directoryToReveal(_ url: URL) -> Reveal {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        if values?.isDirectory == true, values?.isPackage != true { return .open(url) }
        return .select(url)
    }

    static func reveal(_ url: URL) {
        switch directoryToReveal(url) {
        case let .open(folder):
            NSWorkspace.shared.open(folder)
        case let .select(item):
            NSWorkspace.shared.activateFileViewerSelecting([item])
        }
    }
}

// MARK: - NSWindowDelegate

extension SteamWindow: NSWindowDelegate {
    func windowShouldClose(_ window: NSWindow) -> Bool {
        if role == .desktop {
            hide()
            // Preserve the library and embedded pages but detach the view
            // tree so WebKit has no offscreen window to commit layers into.
            if let content = window.contentView {
                parkedDesktopContent = content
                window.contentView = nil
            }
            return false
        }
        if hidesOnClose {
            hide()
            return false
        }
        savePlacement()
        close()
        return false
    }

    func windowDidBecomeKey(_: Notification) {
        cancelPendingKeyboardPress()
        ensureWebKeyboardResponder()
        clearHoverAppearance()
    }

    func windowDidResize(_: Notification) {
        savePlacement()
        notifyPage("window_resized")
    }

    func windowDidMove(_: Notification) {
        savePlacement()
        notifyPage("window_moved")
    }
}

extension SteamWindow {
    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame: NSRect) -> NSRect {
        window.screen?.visibleFrame ?? defaultFrame
    }
}
