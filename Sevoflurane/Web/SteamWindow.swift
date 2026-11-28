import AppKit
import WebKit

/// One of Steam's windows, hosted in a real `NSWindow`.
///
/// Under CEF each popup is an OS window driven through `SteamClient.Window`
/// (show, hide, move, resize, close); pointing that one namespace at an
/// `NSWindow` makes Steam's chrome, context menus and window controls work
/// unmodified.
@MainActor
final class SteamWindow: NSObject {
    let webView: WKWebView
    private(set) var role: SteamWindowRole
    private(set) var name: String

    /// Set by Steam on windows whose close button hides rather than closes.
    private var hidesOnClose = false
    private var hasControllerFocus = false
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

    /// The hosting window's AppKit frame, for WebKit's window-frame delegate
    /// (``SteamWebCoordinator``).
    var appKitFrame: CGRect {
        window?.frame ?? .zero
    }

    /// Whether the hosting window is ordered in. A menu and the game overlay
    /// stay ordered in at alpha 0 so their pages keep rendering, and count as
    /// visible only once faded in.
    var isWindowVisible: Bool {
        if usesOriginalGameOverlay { return false }
        guard let window, window.isVisible else { return false }
        // Menus stay ordered in at alpha 0 so their pages keep rendering;
        // they count as visible only once faded in.
        return !role.keepsPageVisibleWhenHidden || window.alphaValue > 0
    }

    func ownsWindow(_ candidate: NSWindow) -> Bool {
        window === candidate
    }

    var requestedSize: CGSize
    var requestedOrigin: CGPoint?
    private var minimumSize: CGSize?
    private var maximumSize: CGSize?
    private(set) var requestsInitialFullScreen = false
    private var enteredInitialFullScreen = false

    /// Regions the window may be dragged by, in web coordinates from the
    /// content's top-left, reported by the chrome scripts.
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

    /// Lets a covered window stop rendering, per its role. Applied once the
    /// popup names itself; until then it keeps rendering.
    private func applyOcclusionPolicy() {
        SteamWebHost.setOcclusionDetection(
            role.allowsOcclusionDetection && !isGamePopup && !occlusionDetectionSuspended, on: webView,
        )
    }

    /// Keeps the page visible to WebKit while covered, for benchmark runs
    /// only.
    private var occlusionDetectionSuspended = false

    func suspendOcclusionDetection(_ suspended: Bool) {
        occlusionDetectionSuspended = suspended
        applyOcclusionPolicy()
    }

    /// Builds the `NSWindow` for this popup's role, hidden: Steam paints
    /// first and asks for `ShowWindow` or `BringToFront` afterwards.
    func realize() {
        guard window == nil, role != .context else { return }
        guard !usesOriginalGameOverlay else { return }

        if role == .toast { host?.refreshToastViewport() }
        let content = NSRect(origin: .zero, size: requestedSize)
        let window = makeWindow(content: content)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        // Every window is rebuilt from the page that opened it.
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

    /// Builds the window again for `newRole`: the window class, level and
    /// chrome all follow the role. The page stays loaded; the old window goes
    /// without the close path, which would tell Steam the popup closed.
    private func rebuild(as newRole: SteamWindowRole) {
        setBigPictureControllerFocus(false)
        role = newRole
        applyOcclusionPolicy()
        titleObservation = nil
        if let old = window {
            old.delegate = nil
            old.orderOut(nil)
            old.contentView = nil
        }
        window = nil
        realize()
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
        // WKWebView's tracking is key-window gated, and the desktop needs
        // hover while a menu holds key for its menu-dismissal logic.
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
    /// Answers one call the shim routes here: a `SteamClient.Window` method,
    /// or a message of the app's own. The return value resolves the page's
    /// promise, so it must stay JSON-representable.
    func perform(_ function: String, _ args: [Any]) -> Any? {
        if let call = SteamSurface.WindowCall(rawValue: function) { return answer(call, args) }
        return performOwn(function, args)
    }

    /// Answers one of Steam's own window calls (``SteamSurface/WindowCall``).
    private func answer(_ call: SteamSurface.WindowCall, _ args: [Any]) -> Any? {
        let function = call.rawValue
        switch call {
        case .showWindow, .setKeyFocus, .markLastFocused, .setForegroundWindow:
            show(activating: true)
        case .bringToFront:
            // `k_EWindowBringToFrontWithoutForcingOS` (2) marks
            // `bNoFocusWhenShown` windows (hover supernavs); giving those key
            // blurs the desktop, which dismisses the menu 30ms after it opens.
            show(activating: (args.first as? NSNumber)?.intValue != 2)
        case .hideWindow:
            hide()
        case .close:
            close()
        case .minimize:
            // Steam minimizes the chat it just opened for a message so it
            // flashes in the taskbar; miniaturizing a window that was never
            // shown would put a phantom in the Dock instead.
            window?.miniaturize(nil)
        case .toggleMaximize:
            window?.zoom(nil)
        case .toggleFullScreen:
            window?.toggleFullScreen(nil)
        case .moveTo, .moveToLocation:
            // A third argument carries the target monitor's scale factor,
            // because on Windows these are physical pixels. AppKit points are
            // already the page's own units, so it is dropped.
            // A dialog's place is the app's: Steam would put it bottom-left.
            if !ownsScreenPlacement, role != .gameOverlay, role != .dialog,
               let point = geometry(args, at: 0 ..< 2, from: function) {
                moveTo(x: Self.clampedOffset(point[0]), y: Self.clampedOffset(point[1]))
            }
        case .resizeTo:
            // The overlay follows the game's frame, not Steam's full-screen size.
            if role != .gameOverlay, let size = geometry(args, at: 0 ..< 2, from: function) {
                let size = Self.clampedSize(width: size[0], height: size[1])
                resizeTo(width: size.width, height: size.height)
            }
        case .positionWindowRelative:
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
        case .setMinSize:
            if let size = geometry(args, at: 0 ..< 2, from: function) {
                minimumSize = Self.clampedSize(width: size[0], height: size[1])
                window?.contentMinSize = minimumSize ?? .zero
            }
        case .setMaxSize:
            if let size = geometry(args, at: 0 ..< 2, from: function) {
                maximumSize = Self.clampedSize(width: size[0], height: size[1])
                window?.contentMaxSize = maximumSize ?? .zero
            }
        case .setHideOnClose:
            hidesOnClose = args.first as? Bool ?? false
        case .setWindowFlashing:
            if args.first as? Bool ?? false {
                NSApp.requestUserAttention(.informationalRequest)
            }
        case .isWindowMinimized:
            return window?.isMiniaturized ?? false
        case .isWindowMaximized:
            return window?.isZoomed ?? false
        case .getWindowDimensions, .getWindowDetails:
            return dimensions()
        case .getDefaultMonitorDimensions:
            return monitorDimensions()
        case .getMousePositionDetails:
            let point = SteamScreenSpace.steamMouseLocation
            return ["x": point.x, "y": point.y]
        case .defaultMonitorHasFullscreenWindow:
            return false
        case .getWindowRestoreDetails:
            // An opaque token Steam hands back to `PositionWindowRelative` to
            // name the window a menu is placed against.
            return name
        }
        return nil
    }

    /// Takes one message of the shim or of an injected script.
    private func performOwn(_ function: String, _ args: [Any]) -> Any? {
        switch function {
        case "__adopt":
            adopt(name: string(args, 0), parameters: string(args, 1))
        case "__dragRegions":
            dragRegions = rects(args.first)
        case "__openLocalDirectory":
            // "Browse local files"; the client's handler would open Wine's
            // explorer.exe.
            if let target = SteamBottle.macURL(fromWindowsPath: string(args, 0)) {
                Self.reveal(target)
            }
        case "__browseScreenshots":
            // The first argument is the game id in both routes; the folder is
            // revealed rather than the screenshot the handle names.
            if let folder = SteamBottle.screenshots(forApp: string(args, 0)) {
                Self.reveal(folder)
            }
        case "__openSoundSettings":
            // The input recorded from is the Mac's, not the bottle's.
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
            if let appID = Int(string(args, 0)) {
                MacBuildHandoff.playMacBuild(appID: appID)
            }
        case "__unreadChats":
            // The shim's NATIVE_TAPS.
            host?.noteUnreadChats((args.first as? NSNumber)?.intValue ?? 0)
        case "__gameAction":
            host?.noteGameAction(
                phase: string(args, 0),
                appID: string(args, 1),
                task: string(args, 2),
                actionID: string(args, 3),
            )
        case "__steamCallFailure":
            host?.noteSteamCallFailure(string(args, 0))
        case "__installWizard":
            host?.noteInstallWizard(
                state: (args.first as? NSNumber)?.intValue ?? 0,
                appID: string(args, 1),
            )
        case "__jsError":
            // A page error the shim's guard caught, with the stack Steam's
            // error boundary swallows.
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
            // Read through NSNumber so a stray `NaN` cannot trap `Int(_:)`.
            performBrowserView(
                id: (args.first as? NSNumber)?.intValue ?? 0,
                method: string(args, 1),
                args: Array(args.dropFirst(2)),
            )
        default:
            // Steam's window-manager calls with no AppKit counterpart
            // (``SteamSurface/WindowCall/unanswered``).
            break
        }
        return nil
    }

    // swiftlint:enable cyclomatic_complexity function_body_length

    // MARK: - Adoption

    /// Applies the identity Steam gave the popup, sent by the shim once
    /// `window.open` returns. `parameters` is the query of the popup's
    /// `about:blank?…` URL, carrying size limits and creation flags.
    func adopt(name: String, parameters: String) {
        guard window == nil else {
            // The 400ms orphan fallback won the race against Steam's real
            // adoption: the window is built, but the identity should still
            // land — the name is what `/windows` and menu parent lookups key
            // on.
            if self.name.isEmpty, !name.isEmpty {
                self.name = name
                role = SteamWindowRole(popupName: name)
                setBigPictureControllerFocus(window?.isKeyWindow == true)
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
        // `Double("nan")` and `Double("inf")` both parse; these become
        // window sizes.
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

    /// Whether a show of the login window arrived while the host deferred it;
    /// ``SteamWebHost/releaseWindowHold()`` replays it.
    private(set) var showWasDeferredByHold = false

    /// Until when Steam's own show and focus calls leave another app in
    /// front: set for a window that came back after its client restarted
    /// while the user was elsewhere, since the booting page asks for focus.
    var staysBehindUntil: ContinuousClock.Instant?

    private var staysBehind: Bool {
        guard let staysBehindUntil, !NSApp.isActive else { return false }
        return ContinuousClock.now < staysBehindUntil
    }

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
            // A stopping client asks for its windows once more; nothing new
            // comes up.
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
        guard activating, role != .hover, !staysBehind else {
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

    /// Puts the window away. A menu or the overlay fades to alpha 0 instead
    /// of ordering out, keeping its page `visible`: Steam syncs popup state to
    /// DOM visibility, and the ~100ms gap after `orderFront` reads as a menu
    /// that failed to appear, which made the supernav blink.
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

    /// Hides a menu through the menu instance it renders for, which also
    /// takes down the owner window's full-size `ContextMenuMouseOverlay`;
    /// closing the popup from this side leaves that overlay eating every
    /// click. Answers whether an instance was found.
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

    /// Ends the popup from our side, closing the browsing context too so
    /// Steam's popup manager does not keep it as open.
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

    /// Steam's embedded web content (store, community, profile), each a child
    /// web view over this window's, placed by the bounds Steam computes.
    private var browserViews: [Int: BrowserViewChild] = [:]

    /// Whether the Store BrowserView is settled and visible: a WebKit
    /// lifecycle signal, which outlasts Steam's DOM selectors.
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
            // Mirror the client's session first so the page paints signed in.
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

    /// Why a popup stopped existing, which decides whether the app fires its
    /// `unload` (``SteamWebHost/notifyPopupUnloaded(named:)``). Never fire it
    /// during page teardown: `CPopup.OnClose` then reads as the user closing
    /// the window, which for `SP DesktopLoginWindow` means quit.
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
    func detach(reason: DetachReason) {
        setBigPictureControllerFocus(false)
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

    /// Tells the popup its frame changed, as CEF posts it.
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

    /// The named arguments as finite numbers, or `nil` when any is not.
    ///
    /// Steam sends `NaN` (a menu placed against a window that has gone).
    /// `-[NSWindow _reallySetFrame:]` raises on a non-finite frame, and the
    /// exception unwinds out of the Swift concurrency frame, skipping the pop
    /// of its executor-tracking record; the app then segfaults hours later in
    /// WebKit on the next `@MainActor` check.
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

    // The foreground window lives in AppKit. Tell Windows Steam when to
    // activate its ClientUI controller layout and when to return it to the game.
    private func setBigPictureControllerFocus(_ focused: Bool) {
        guard role == .bigPicture, hasControllerFocus != focused,
              let context = host?.context?.webView else { return }
        hasControllerFocus = focused
        context.evaluateJavaScript(SteamSurface.Call.forceConfiguratorFocus.invocation(String(focused)))
    }

    func windowDidResignKey(_: Notification) {
        setBigPictureControllerFocus(false)
    }

    func windowDidBecomeKey(_: Notification) {
        setBigPictureControllerFocus(true)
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
