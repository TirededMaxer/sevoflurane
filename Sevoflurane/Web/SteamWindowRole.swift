import Foundation

/// What a popup Steam opened is for.
///
/// The popup's name is the only thing that tells the desktop window from a
/// context menu before either has content (both start as `about:blank`). The
/// popup manager builds names from fixed bases (`SP Desktop`,
/// `contextmenu_<n>`) plus a `_uid<pid>` suffix.
nonisolated enum SteamWindowRole {
    /// The hidden page that hosts Steam's JavaScript and opens everything else.
    case context
    /// The main desktop window — nav, library, store.
    case desktop
    /// Big Picture Mode, with Steam's own controls and fullscreen setting.
    case bigPicture
    /// The first-run login window.
    case login
    /// The on-screen keyboard: a floating panel that must not steal key focus
    /// from whatever is being typed into.
    case keyboard
    /// The controller configurator.
    case controllerConfig
    /// A context menu, root menu, or supernav flyout.
    case menu
    /// Steam mini-profile hover cards, drawn without an OS titlebar.
    case hover
    /// The friends list.
    case friends
    /// A chat window — one friend, a group, or several in tabs.
    case chat
    /// One of Steam's own notification toasts. Steam draws these into a
    /// borderless popup of their own, which under CEF is a Windows toast in
    /// the corner of the screen. The same Steam content is shown here in
    /// a non-activating panel anchored to the display’s bottom-right corner.
    case toast
    /// Steam's off-screen game page. CEF and GameOverlayRenderer own its
    /// browser, input and lifetime; the desktop host creates no mirror window.
    case gameOverlay
    /// Steam's generic modal dialog (`PopupWindow_…`), such as "Shutting down
    /// Steam": a non-activating panel centered on the desktop window as its
    /// child.
    case dialog
    /// Anything else Steam pops out: game notes, broadcasts, the overlay.
    case auxiliary

    init(popupName: String) {
        let base = Self.base(ofPopupNamed: popupName)
        self = Self.names.first { $0.match.matches(base: base) }?.role ?? .auxiliary
    }

    /// How Steam spells one popup's name.
    enum NameMatch: Equatable, Sendable {
        /// The whole base. Exact, or `SP DesktopLoginWindow` would classify
        /// as the desktop window.
        case exact(String)
        /// The start of a base Steam numbers or suffixes per instance
        /// (`contextmenu_10`, `notificationtoasts_1_desktop`).
        case prefix(String)

        /// The match for one of Steam's popup names (``SteamSurface/Popup``).
        static func named(_ popup: SteamSurface.Popup) -> NameMatch {
            popup.isWholeName ? .exact(popup.rawValue) : .prefix(popup.rawValue)
        }

        func matches(base: String) -> Bool {
            switch self {
            case let .exact(name): base == name
            case let .prefix(start): base.hasPrefix(start)
            }
        }
    }

    /// Every name Steam gives a popup and its role, read by
    /// ``init(popupName:)`` and by the twin sweep. Fixed bases come first, so
    /// a prefix cannot take a name a fixed base claims.
    static let names: [(match: NameMatch, role: SteamWindowRole)] = [
        (.exact("SP Desktop"), .desktop),
        (.exact("SP BPM"), .bigPicture),
        (.exact("SP DesktopLoginWindow"), .login),
        (.exact("SP Keyboard"), .keyboard),
        (.exact("SP Controller Configurator"), .controllerConfig),
        (.prefix("contextmenu_"), .menu),
        (.exact("hoverpopup"), .hover),
        (.prefix("friendslist"), .friends),
        (.prefix("chat_"), .chat),
        (.prefix("notificationtoasts"), .toast),
        (.prefix("desktopoverlay"), .gameOverlay),
        (.prefix("gamepadoverlay"), .gameOverlay),
        (.prefix("PopupWindow_"), .dialog),
    ]

    /// A popup's name before its `_uid<pid>` suffix.
    static func base(ofPopupNamed popupName: String) -> String {
        guard let range = popupName.range(of: SteamSurface.popupInstanceMarker) else { return popupName }
        return String(popupName[..<range.lowerBound])
    }

    /// The kinds the bottled client keeps a second copy of: this app draws
    /// the desktop, friends, chat and corner toasts. The client's copy is
    /// a window nobody should see, and hiding it costs nothing.
    ///
    /// Every other kind is the client's alone — an install or EULA modal, the
    /// sign-in window, a menu, a game's own popup — and a sweep that hides
    /// one takes away a window the user was given for a reason.
    static let twinRoles: Set<SteamWindowRole> = [.toast, .desktop, .friends, .chat]

    /// The names of ``twinRoles``.
    static var twinNames: [NameMatch] {
        names.filter { twinRoles.contains($0.role) }.map(\.match)
    }

    /// Which UI instance opened a popup, from its `_uid<n>` suffix: 0 is the
    /// desktop UI, and a game's overlay stamps the game's pid
    /// (`friendslist_uid2220`).
    static func instanceUID(ofPopupNamed popupName: String) -> Int {
        guard let range = popupName.range(of: "_uid", options: .backwards) else { return 0 }
        // Steam toasts append the notification id after the game id:
        // notificationtoasts_uid730-123. Match the numeric instance prefix.
        return Int(popupName[range.upperBound...].prefix(while: { $0.isNumber })) ?? 0
    }

    /// Steam renders these pages inside the game. They must never acquire a
    /// second NSWindow or be hidden/closed by the desktop mirror.
    static func usesOriginalGameOverlay(popupName: String) -> Bool {
        let role = Self(popupName: popupName)
        if role == .gameOverlay { return true }
        // All game UI, including notifications, stays in Windows Steam.
        return instanceUID(ofPopupNamed: popupName) != 0
            && role != .desktop && role != .login && role != .bigPicture
            && role != .context
    }

    var hasNativeFrame: Bool {
        switch self {
        case .desktop, .login, .bigPicture, .controllerConfig, .friends, .chat, .auxiliary, .dialog: true
        case .context, .menu, .hover, .keyboard, .toast, .gameOverlay: false
        }
    }

    /// Panels never activate the app. The game overlay takes key while
    /// active but must never promote the app to a regular one.
    var isPanel: Bool {
        self == .menu || self == .hover || self == .keyboard || self == .gameOverlay || self == .dialog || self == .toast
    }

    /// Steam observes these popup documents even while they are hidden.
    /// Park the native panel transparently so visibility changes cannot dismiss it.
    var keepsPageVisibleWhenHidden: Bool { self == .menu || self == .hover }

    /// Original popup headers declare their blank draggable regions. The
    /// document keeps its own title, controls, fonts and layout.
    var hasPopupChrome: Bool {
        switch self {
        case .auxiliary, .controllerConfig, .chat, .friends, .dialog, .bigPicture: true
        default: false
        }
    }

    /// The context page stays hidden; all user-facing Steam windows may show.
    var isShowable: Bool {
        self != .context && self != .gameOverlay
    }

    /// Whether a frame that lands on no display is a mistake.
    ///
    /// A window a person opens and then goes looking for has to be somewhere
    /// they can reach. The kinds left out are the ones
    /// Steam deliberately puts nowhere: a context menu is parked far
    /// off-screen between uses and re-placed against its parent on every
    /// show, a toast is anchored by this app, the keyboard is a panel Steam
    /// positions itself, and the overlay is placed over the game.
    var needsAReachableFrame: Bool {
        switch self {
        case .context, .menu, .hover, .keyboard, .toast, .gameOverlay: false
        case .desktop, .bigPicture, .login, .controllerConfig, .auxiliary, .friends, .chat, .dialog: true
        }
    }

    /// Whether WebKit may mark this window's page hidden when the occlusion
    /// service says it is covered — which stops animations, rAF, and the layer
    /// commits behind them.
    ///
    /// On for the windows that are genuinely on screen and can genuinely be
    /// covered: an obscured library should no more animate here than Steam's
    /// own client animates one on Windows. Off for the kinds whose pages
    /// would otherwise never run at all: the context page lives in a window
    /// with no size, a toast must keep running its
    /// dismissal timer to tick, and pop-up-level panels report as occluded
    /// even while visible — their pages then never run their fade-ins, and
    /// Steam's menu re-measure loop flickers the window.
    var allowsOcclusionDetection: Bool {
        switch self {
        case .context, .menu, .hover, .keyboard, .toast, .gameOverlay: false
        case .desktop, .bigPicture, .login, .controllerConfig, .auxiliary, .friends, .chat, .dialog: true
        }
    }
}
