import Foundation

/// The objects Steam's page keeps on `window`, and the properties and
/// methods of theirs the app's scripts read, call or wrap.
nonisolated extension SteamSurface {
    private static func global(_ name: String, _ use: String) -> Entry {
        Entry(.global, name, use, .global)
    }

    /// A property, or with `passes` a method the app calls with that many arguments.
    private static func member(_ name: String, _ use: String, passes: Int? = nil) -> Entry {
        Entry(.member, name, use, .identifier(passes: passes))
    }

    /// A field Steam's scripts never spell: the native half fills it in, or
    /// the app sends it and nothing in the page reads it.
    private static func unprobed(_ name: String, _ use: String, _ reason: String) -> Entry {
        Entry(.member, name, use, .unchecked(reason))
    }

    private static let nativeField = "filled in by the client's native half; Steam's scripts do not name it"

    static let globals: [Entry] = [
        global("App", "whether the client's UI has finished booting; the signed-in account"),
        global("appStore", "the library: every app's overview"),
        global("appDetailsStore", "a game's details: platforms, compatibility tool, shortcut fields"),
        global("collectionStore", "the library's collections; page readiness"),
        global("uiStore", "the library's two filters, for the Mac filter chip"),
        global("settingsStore", "client settings: Steam Play, rendering"),
        global("SteamUIStore", "the window store, the navigator and the running apps"),
        global("g_PopupManager", "every popup Steam has open, by name"),
        global("g_FriendsUIApp", "the friends list, chats, message sounds"),
        global("friendStore", "friends' names and states"),
        global("NotificationStore", "the Steam toast queue shared between renderers"),
        global("MainWindowBrowserManager", "the main window's current route"),
        Entry(.global, "webpackChunksteamui", "reaching Steam's modules", .moduleRegistry),
    ]

    static let members: [Entry] = boot + library + details + filters + navigation + popups + modals
        + friends + chatSync + notifications + clientAnswers + streamer + react

    private static let boot: [Entry] = [
        member("GetServicesInitialized", "whether the client's UI has finished booting", passes: 0),
        member("m_bIsInitialized", "whether the library has loaded, before reading shortcuts"),
        member("WindowStore", "page readiness; the main window instance"),
        member("MainWindowInstance", "page readiness; the main window's navigator"),
        member("allAppsCollection", "page readiness; the games asked of the compatibility service"),
        member("GetClientSetting", "reading Steam's rendering settings before Low Power Mode lowers them", passes: 1),
        member("settings", "the client's settings object"),
        member("bCompatEnabled", "whether Steam Play is on, for the macOS version choice"),
        member("PLATFORM", "the platform Steam's config reports, answered as linux to list Properties › Compatibility"),
    ]

    private static let library: [Entry] = [
        member("allApps", "listing the library"),
        member("GetAppOverviewByAppID", "one game's overview", passes: 1),
        member("appid", "an app's id"),
        member("display_name", "a game's name"),
        member("app_type", "telling games (1) from tools, software and soundtracks"),
        member("BIsModOrShortcut", "leaving mods and shortcuts out of the compatibility marks", passes: 0),
        member("BIsShortcut", "the library's Windows-program shortcuts", passes: 0),
        member("installed", "whether a game is installed"),
        member("local_per_client_data", "whether a game is installed on this computer"),
        member("per_client_data", "the other computers a game is installed on"),
        member("clientid", "telling this computer (\"0\") from the account's others"),
        member("client_name", "naming the computer a game is installed on"),
        unprobed("clientdata", "a game's update state", nativeField),
        member("size_on_disk", "sevo app list"),
        unprobed("minutes_playtime", "sevo app list", nativeField),
        member("steam_deck_compat_category", "Steam's Deck verdict, sent with the compatibility lookup"),
        member("display_status", "the status under a game's name; 8 is a Steam Cloud sync"),
        member("sort_as", "sorting the menu bar's library as Steam does"),
        member("rt_last_time_played", "the menu bar's recent games"),
        member("RunningApps", "what Steam believes is running, which gates every launch"),
    ]

    private static let details: [Entry] = [
        member("GetAppDetails", "a game's details", passes: 1),
        member("RequestAppDetails", "asking Steam to load a game's details", passes: 1),
        member("vecPlatforms", "whether a game has a macOS build (\"osx\")"),
        member("strCompatToolName", "the compatibility tool a game is mapped to"),
        member("strShortcutExe", "a shortcut's program"),
        member("strShortcutStartDir", "a shortcut's working folder"),
        member("strLaunchOptions", "a game's or shortcut's launch options"),
    ]

    private static let filters: [Entry] = [
        member("currentAppFilter", "the left list's filter, for the Mac filter chip"),
        member("collectionsAppFilter", "the grids' filter, for the Mac filter chip"),
        member("MatchesImpl", "wrapped so the Mac filter chip hides games", passes: 1),
        member("MatchesScoredImpl", "wrapped so the Mac filter chip hides games from search", passes: 1),
        member("bIsEmpty", "wrapped so a filter with the chip on is not skipped as empty"),
    ]

    private static let navigation: [Entry] = [
        member("NavigateToSteamWeb", "opening a Steam web URL in the desktop client", passes: 1),
        member("Navigator", "the main window's navigator"),
        member("Home", "sending the main window to the library", passes: 0),
        member("m_lastLocation", "the game page the main window shows"),
    ]

    private static let popups: [Entry] = [
        member("strName", "attaching the popup browser view to its Steam window"),
        member("OnScrollParentScroll", "removing showcase drag listeners from their original window"),
        member("OnGlobalMouseMove", "removing showcase drag listeners from their original window"),
        member("OnGlobalMouseUp", "removing showcase drag listeners from their original window"),
        member("m_refOuter", "removing showcase drag listeners from their original window"),
        member("m_refSortableContainer", "removing showcase drag listeners from their original window"),
        member("m_resizeObserver", "removing showcase drag listeners from their original window"),
        member("m_mapPopups", "every popup by name"),
        member("GetPopups", "sevo app install: finding the license dialog", passes: 0),
        member("m_popup", "a popup's window object"),
        member("m_strName", "a popup's name"),
        member("m_strTitle", "a popup's title, which names a root menu"),
    ]

    private static let modals: [Entry] = [
        member("Hide", "closing a menu through its own instance", passes: 0),
    ]

    private static let friends: [Entry] = [
        member("GetDefaultBrowserContext", "the context Steam opens friends windows in", passes: 0),
        member("ShowPopupFriendsList", "opening the friends list", passes: 3),
        member("UIStore", "the friends UI's store"),
        member("ShowFriendChatDialogWhenReady", "opening a friend conversation", passes: 4),
        member("BShowIncomingChatMessages", "refusing chat windows nobody asked for", passes: 0),
        member("GetPlayer", "a friend's own sound setting", passes: 1),
    ]

    private static let chatSync: [Entry] = [
        member("CMInterface", "the Steam connection used by chat"),
        member("GetServiceTransport", "the Steam connection used by chat", passes: 0),
        member("logged_on", "the Steam connection used by chat"),
        member("ConvertTo64BitString", "the Steam connection used by chat", passes: 0),
        member("Body", "observing the outcome of Steam chat operations", passes: 0),
        member("SendMsg", "observing the outcome of Steam chat operations"),
        member("SendNotification", "observing the outcome of Steam chat operations"),
        member("DispatchMessage", "observing the outcome of Steam chat operations"),
        member("Hdr", "observing the outcome of Steam chat operations", passes: 0),
        member("GetEResult", "observing the outcome of Steam chat operations", passes: 0),
        member("AckChatMessage", "recognizing chat history and read-state service messages"),
        member("AckMessage", "recognizing chat history and read-state service messages"),
        member("DeleteChatMessages", "recognizing chat history and read-state service messages"),
        member("SendChatMessage", "recognizing chat history and read-state service messages"),
        member("SendMessage", "recognizing chat history and read-state service messages"),
        member("UpdateMessageReaction", "recognizing chat history and read-state service messages"),
        member("ChatStore", "finding open friend and group conversations"),
        member("FriendChatStore", "finding open friend and group conversations"),
        member("GetAllChats", "finding open friend and group conversations", passes: 0),
        member("FindChatRoom", "finding open friend and group conversations", passes: 2),
        member("GetFriendChat", "finding open friend and group conversations", passes: 2),
        member("unique_id", "finding open friend and group conversations"),
        member("currentChatRoomGroups", "finding open friend and group conversations"),
        member("chatRoomList", "finding open friend and group conversations"),
        member("time_last_message", "refreshing chat history and read state"),
        member("time_last_ack", "refreshing chat history and read state"),
        member("chat_messages", "refreshing chat history and read state"),
        member("m_bChatLogsLoaded", "refreshing chat history and read state"),
        member("LoadFriendMessageSessions", "refreshing chat history and read state", passes: 0),
        member("LoadMyChatRooms", "refreshing chat history and read state", passes: 0),
        member("GetMessagesFromTimeRange", "refreshing chat history and read state", passes: 5),
        member("MergeChatHistoryChunk", "refreshing chat history and read state", passes: 1),
        member("InternalLoadChatLogs", "refreshing chat history and read state", passes: 1),
        member("UpdateLastAckTimeFromServer", "refreshing chat history and read state", passes: 1),
        member("GetMostRecentChatMsg", "updating the preview of the sender's own message", passes: 0),
        member("unAccountID", "updating the preview of the sender's own message"),
        member("CheckShouldNotify", "updating the preview of the sender's own message", passes: 3),
        member("strMessage", "updating the preview of the sender's own message"),
    ]

    private static let notifications: [Entry] = [
        member("DispatchNextToast", "handing off a displayed toast between renderers", passes: 0),
        member("PopNextToastNotification", "handing off a displayed toast between renderers"),
        member("m_rgNotificationToasts", "handing off a displayed toast between renderers"),
        member("notification_id", "handing off a displayed toast between renderers"),
        member("Subscribe", "hearing each toast", passes: 1),
        member("eType", "a toast's kind (8 a friend's message, 9 a group's); a launch option's type"),
        member("eSource", "where a toast came from"),
        member("notificationID", "a toast's id"),
    ]

    /// Fields of what the client answers and of what Steam hands the calls
    /// the app answers.
    private static let clientAnswers: [Entry] = [
        member("strDescription", "a launch option's label"),
        member("strGameName", "the game a launch option names"),
        member("nIndex", "a launch option's index, handed back to ContinueGameAction"),
        member("bWaitingForUI", "whether a launch waits on the user"),
        member("strTaskName", "what a launch waits on"),
        member("rgApps", "the games the install wizard holds"),
        member("nAppID", "a game in the install wizard"),
        member("eInstallState", "the install wizard's page; 0 closed, 8 the license agreement"),
        member("eAppError", "the install wizard's error"),
        member("errorDetail", "the install wizard's error text"),
        member("currentAppID", "the game the install wizard is on"),
        member("unAppID", "the game whose process started or ended"),
        member("bRunning", "whether that game's process is running"),
        member("nFolderIndex", "a library folder's index"),
        member("strFolderPath", "a library folder's path"),
        member("strDriveName", "a library folder's drive"),
        member("strTitle", "a file dialog's title"),
        member("strInitialFile", "a file dialog's starting file"),
        member("rgFilters", "a file dialog's file types"),
        member("bSaveMode", "whether a file dialog saves"),
        member("bChooseDirectory", "whether a file dialog picks a folder"),
        member("flHorizontalScale", "the monitor's scale, answered to GetDefaultMonitorDimensions"),
        member("flVerticalScale", "the monitor's scale, answered to GetDefaultMonitorDimensions"),
        member("nFullWidth", "the monitor's size, answered to GetDefaultMonitorDimensions"),
        member("nFullHeight", "the monitor's size, answered to GetDefaultMonitorDimensions"),
        member("nFullLeft", "the display bounds Steam uses when placing windows"),
        member("nFullTop", "the display bounds Steam uses when placing windows"),
        member("nUsableLeft", "the display bounds Steam uses when placing windows"),
        member("nUsableTop", "the display bounds Steam uses when placing windows"),
        member("nUsableWidth", "the display bounds Steam uses when placing windows"),
        member("nUsableHeight", "the display bounds Steam uses when placing windows"),
    ]

    /// What Streamer Mode reads to learn the names and pictures it hides.
    private static let streamer: [Entry] = [
        member("m_CurrentUser", "Streamer Mode: the signed-in account"),
        member("strAccountName", "Streamer Mode: the account name to hide"),
        member("strAccountBalance", "Streamer Mode: the wallet balance to hide"),
        member("strAccountBalancePending", "Streamer Mode: the pending balance to hide"),
        member("m_FriendsUIFriendStore", "Streamer Mode: the friends store's own cache"),
        member("m_self", "Streamer Mode: the signed-in player"),
        member("m_persona", "Streamer Mode: a player's persona"),
        member("m_strPlayerName", "Streamer Mode: a player's name"),
        member("m_strNickname", "Streamer Mode: a friend's nickname"),
        member("m_strAvatarHash", "Streamer Mode: a player's picture"),
        member("m_unAccountID", "Streamer Mode: a player's account id"),
        member("m_unGamePlayedAppID", "Streamer Mode: ordering friends as the list does"),
        member("m_ePersonaState", "Streamer Mode: ordering friends as the list does"),
        member("m_mapPlayerCache", "Streamer Mode: every player Steam has seen"),
        member("allFriends", "Streamer Mode: the friends list"),
        member("m_ChatStore", "Streamer Mode: group chats"),
        member("m_mapChatGroups", "Streamer Mode: group chats"),
        member("m_rgGroupMembersSummary", "Streamer Mode: a group's members"),
        member("m_groupMembers", "Streamer Mode: a group's members"),
        member("m_FriendStore", "Streamer Mode: looking up a group member"),
    ]

    /// React's own bookkeeping, which Steam's bundle carries.
    private static let react: [Entry] = [
        Entry(.member, "__reactFiber$", "reaching the component behind a DOM element", .text(["__reactFiber$"]), tokens: ["__reactFiber"]),
        member("memoizedProps", "reading a component's props: an app id, a menu's instance, the modal manager"),
    ]
}
