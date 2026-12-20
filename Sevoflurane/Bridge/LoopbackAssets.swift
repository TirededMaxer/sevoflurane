import CryptoKit
import Foundation
import Synchronization

/// The client's own origin, `https://steamloopback.host`, as this page has to
/// address it.
///
/// CEF serves Steam's UI from that origin and answers a handful of synthetic
/// paths under it: window icons, overlay thumbnails, game recordings. In
/// WebKit the host does not exist, and a `postMessage` whose `targetOrigin`
/// does not match the receiver is silently dropped, which silences the
/// friends and chat channel with nothing in any log. So the origin is
/// rewritten out of the bundle as it is served.
///
/// The character after the literal picks the rewrite. A literal that ends its
/// string is an origin the bundle compares or posts to, and becomes this
/// server's own. Anything else is the head of a URL, and moves under
/// ``pathPrefix`` where the bridge can answer it.
nonisolated enum LoopbackAssets {
    static let clientOrigin = "https://" + SteamSurface.loopbackHost

    /// The path under which the bridge answers what CEF serves at
    /// ``clientOrigin``.
    static let pathPrefix = "/__loopback"

    /// Steam's virtual resources. Route only named client endpoints, never
    /// arbitrary paths in the install or the account's userdata directory.
    private static let clientDirectories = [
        "/clientassets/avatars/", "/clientassets/achievements/",
        "/clientassets/libraryhero/", "/clientassets/libraryheroblur/",
        "/assets/", "/steaminputuservirtualmenuicon/", "/gamenotes/",
        "/gamerecordings/", "/screenshots/", "/game_markers/",
        "/uioverrides/movies/", "/systemreports/",
    ]

    /// The same resource can arrive via a rewritten URL or a relative URL.
    static func loopbackPath(for path: String) -> String? {
        if path.hasPrefix(pathPrefix + "/") {
            return unprefixed(String(path.dropFirst(pathPrefix.count)))
        }
        return isClientSynthesized(path) ? path : nil
    }

    /// A path under ``pathPrefix`` with the route's own URL stripped from its
    /// head, as often as it repeats. The bundle prefixes a value with the
    /// client's origin unless it starts with `https://` (sp.js `fu`), and the
    /// rewritten origin is `http://`, so a URL that went through two such
    /// helpers arrives as `/http://127.0.0.1:<port>/__loopback/screenshots/…`.
    static func unprefixed(_ path: String) -> String {
        let route = "/" + pageOrigin + pathPrefix
        var path = path
        while path.hasPrefix(route + "/") { path.removeFirst(route.count) }
        return path
    }

    /// Check both the literal route and the decoded components. Only Steam
    /// resolves the current account, font variant, and controller icon set.
    static func isClientSynthesized(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.hasPrefix("//"),
              let decoded = path.removingPercentEncoding,
              !decoded.contains("\\"), !decoded.contains("%"),
              !decoded.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !decoded.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        else { return false }
        switch path {
        case "/windows/icon", "/overlays/thumbnail", "/custom_fonts/clientui.uifont":
            return true
        default:
            break
        }
        if clientDirectories.contains(where: path.hasPrefix) { return true }
        if path.hasPrefix("/appdetails/") {
            return path.dropFirst().wholeMatch(of: #/appdetails/(?:[0-9]+|achievement_progress)\.json/#) != nil
        }
        if path.hasPrefix("/cloudstorage/") {
            return path.dropFirst().wholeMatch(of: #/cloudstorage/cloud-storage-namespace(?:s|-[0-9]+(?:\.modified)?)\.json/#) != nil
        }
        return path.hasPrefix("/appcontrollericons")
            && path.dropFirst().wholeMatch(of: #/appcontrollericons[0-9]+/.+/#) != nil
    }

    static var pageOrigin: String { "http://127.0.0.1:\(BridgePorts.steamUI)" }

    /// Install directories holding the account: sign-in tokens and account
    /// list, per-user data, logs, and dumps with process memory.
    static let privateDirectories: Set<String> = ["config", "userdata", "logs", "dumps"]

    /// Whether a path under ``pathPrefix`` may be read from the Steam install:
    /// never a root file (`ssfn*`, `*.vdf`, binaries) or one under
    /// ``privateDirectories``. Judged decoded, normalized and case-blind, as
    /// the file system resolves it.
    static func isServable(_ path: String) -> Bool {
        guard let decoded = path.removingPercentEncoding else { return false }
        let components = URL(fileURLWithPath: "/" + decoded).standardizedFileURL.pathComponents.dropFirst()
        guard components.count >= 2, let top = components.first?.lowercased() else { return false }
        return !privateDirectories.contains(top)
    }

    /// Whether a servable path's top folder is one of ``privateDirectories``
    /// on disk. Names are compared by what they open, never by spelling: APFS
    /// folds `conﬁg` and `uſerdata` onto the real folders, and no string
    /// comparison here matches its rules.
    static func opensPrivateDirectory(_ path: String, under root: URL) -> Bool {
        guard let decoded = path.removingPercentEncoding else { return true }
        let components = URL(fileURLWithPath: "/" + decoded).standardizedFileURL.pathComponents.dropFirst()
        guard let top = components.first, let asked = fileIdentity(root.appendingPathComponent(top)) else {
            return false
        }
        return privateDirectories.contains { name in
            fileIdentity(root.appendingPathComponent(name)).map { $0 == asked } ?? false
        }
    }

    private static func fileIdentity(_ url: URL) -> [UInt64]? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return [UInt64(bitPattern: Int64(info.st_dev)), UInt64(info.st_ino)]
    }

    /// Rewrites every occurrence of the client's origin in a text asset.
    static func rewritten(_ text: String) -> String {
        let asOrigin = pageOrigin
        let asURL = pageOrigin + pathPrefix
        var out = ""
        out.reserveCapacity(text.utf8.count + 4096)
        var rest = Substring(text)
        while let hit = rest.range(of: clientOrigin, options: .literal) {
            out += rest[rest.startIndex ..< hit.lowerBound]
            let next = hit.upperBound < rest.endIndex ? rest[hit.upperBound] : "\u{0}"
            out += (next == "\"" || next == "'" || next == "`") ? asOrigin : asURL
            rest = rest[hit.upperBound...]
        }
        out += rest
        return out
    }

    /// Refresh unmounts Library Home after WebKit has cleared its React refs.
    /// Keep the Window used to register the drag listeners so cleanup can
    /// still remove them. Match only Steam's showcase tracker in sp.js.
    static func repairShowcaseListenerCleanup(_ text: String) -> String {
        let start = #"StartGlobalMouseTracking\(\)\{const ([\w$]+)=(\(0,[\w$]+\.[\w$]+\)\(this\.m_refOuter\.current\));\1\.addEventListener\("mouseup",this\.OnGlobalMouseUp\),\1\.addEventListener\("mousemove",this\.OnGlobalMouseMove\),"#
        let stop = #"StopGlobalMouseTracking\(\)\{const ([\w$]+)=\(0,[\w$]+\.[\w$]+\)\(this\.m_refOuter\.current\);\1\.removeEventListener\("mouseup",this\.OnGlobalMouseUp\),\1\.removeEventListener\("mousemove",this\.OnGlobalMouseMove\),this\.props\.scrollElement\.removeEventListener\("scroll",this\.OnScrollParentScroll\),this\.m_resizeObserver\?\.unobserve\(this\.m_refSortableContainer\.current\)\}"#
        guard text.range(of: start, options: .regularExpression) != nil,
              text.range(of: stop, options: .regularExpression) != nil else { return text }
        return text.replacingOccurrences(
            of: start,
            with: #"StartGlobalMouseTracking(){const $1=$2;this.__sevoTrackingWindow=$1,$1.addEventListener("mouseup",this.OnGlobalMouseUp),$1.addEventListener("mousemove",this.OnGlobalMouseMove),"#,
            options: .regularExpression,
        ).replacingOccurrences(
            of: stop,
            with: #"StopGlobalMouseTracking(){const win=this.__sevoTrackingWindow;this.__sevoTrackingWindow=void 0;win?.removeEventListener("mouseup",this.OnGlobalMouseUp);win?.removeEventListener("mousemove",this.OnGlobalMouseMove);this.props.scrollElement?.removeEventListener("scroll",this.OnScrollParentScroll);const target=this.m_refSortableContainer.current;if(target)this.m_resizeObserver?.unobserve(target)}"#,
            options: .regularExpression,
        )
    }

    /// The bytes to serve for `target` when it addresses the client's origin,
    /// or nil when the file is to be served as it sits on disk.
    ///
    /// Few files need this and some are large, so the rewritten copy is cached
    /// under the app's caches directory and the source is read only on a
    /// miss. A file found not to need it is remembered by revision and not
    /// read again.
    static func rewrittenBytes(for target: URL) -> Data? {
        let ext = target.pathExtension.lowercased()
        guard ext == "js" || ext == "css" else { return nil }
        guard let attributes = try? FileManager.default
            .attributesOfItem(atPath: target.path),
            let size = attributes[.size] as? Int,
            let modified = attributes[.modificationDate] as? Date else { return nil }
        let key = cacheKey(path: target.path, size: size, modified: modified)
        if untouched.withLock({ $0.contains(key.name) }) { return nil }
        let cached = cacheDirectory.appendingPathComponent(key.name)
        if let copy = try? Data(contentsOf: cached, options: [.mappedIfSafe]) { return copy }
        guard let data = try? Data(contentsOf: target, options: [.mappedIfSafe]) else { return nil }
        let hasClientOrigin = data.range(of: Data(clientOrigin.utf8)) != nil
        let isSharedSteamUI = target.lastPathComponent == "sp.js"
        guard hasClientOrigin || isSharedSteamUI,
              let text = String(data: data, encoding: .utf8) else {
            untouched.withLock { _ = $0.insert(key.name) }
            return nil
        }
        let compatible = isSharedSteamUI ? repairShowcaseListenerCleanup(text) : text
        let copy = Data((hasClientOrigin ? rewritten(compatible) : compatible).utf8)
        store(copy, at: cached, replacing: key.family)
        return copy
    }

    /// Cache names of file revisions that hold no client origin.
    private static let untouched = Mutex<Set<String>>([])

    private static var cacheDirectory: URL {
        AppIdentity.cachesFolder
            .appendingPathComponent("LoopbackRewrite")
    }

    /// The cache entry for one file revision. `family` hashes the full path,
    /// so two bundles' `main.js` never collide; `name` adds the revision and
    /// the port the rewrite points at.
    static func cacheKey(path: String, size: Int, modified: Date) -> (family: String, name: String) {
        let url = URL(fileURLWithPath: path)
        let digest = SHA256.hash(data: Data(url.standardizedFileURL.path.utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
        let family = "\(url.deletingPathExtension().lastPathComponent)-\(digest)-"
        let stamp = Int(modified.timeIntervalSince1970)
        let compatibilityRevision = url.lastPathComponent == "sp.js" ? "-1" : ""
        return (family, "\(family)\(size)-\(stamp)-\(BridgePorts.steamUI)\(compatibilityRevision).\(url.pathExtension)")
    }

    /// Writes the rewritten copy and drops older revisions of the same file.
    private static func store(_ copy: Data, at url: URL, replacing family: String) {
        let manager = FileManager.default
        try? manager.createDirectory(
            at: cacheDirectory, withIntermediateDirectories: true,
        )
        guard (try? copy.write(to: url, options: [.atomic])) != nil else { return }
        let siblings = (try? manager.contentsOfDirectory(
            at: cacheDirectory, includingPropertiesForKeys: nil,
        )) ?? []
        for sibling in siblings
            where sibling.lastPathComponent != url.lastPathComponent
            && sibling.lastPathComponent.hasPrefix(family) {
            try? manager.removeItem(at: sibling)
        }
    }
}
