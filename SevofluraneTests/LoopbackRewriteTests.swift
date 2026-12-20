import Foundation
import JavaScriptCore
import Testing
@testable import Sevoflurane

/// What the serve-time rewrite does to the bundle's own references to
/// `https://steamloopback.host`. The two outcomes look alike in the source and
/// behave nothing alike in the page: an origin that no longer matches makes
/// `postMessage` a silent no-op, and a URL that keeps the bare origin misses
/// the route that answers it.
struct LoopbackRewriteTests {
    @Test
    func `library refresh removes drag listeners after the React refs clear`() throws {
        let source = #"""
        class Tracker {
          StartGlobalMouseTracking(){const Ar=(0,ur.qf)(this.m_refOuter.current);Ar.addEventListener("mouseup",this.OnGlobalMouseUp),Ar.addEventListener("mousemove",this.OnGlobalMouseMove),this.props.scrollElement.addEventListener("scroll",this.OnScrollParentScroll)}
          StopGlobalMouseTracking(){const Ar=(0,ur.qf)(this.m_refOuter.current);Ar.removeEventListener("mouseup",this.OnGlobalMouseUp),Ar.removeEventListener("mousemove",this.OnGlobalMouseMove),this.props.scrollElement.removeEventListener("scroll",this.OnScrollParentScroll),this.m_resizeObserver?.unobserve(this.m_refSortableContainer.current)}
        }
        const target = new EventTarget(), scroll = new EventTarget();
        const ur = {qf: ref => ref?.win};
        const tracker = new Tracker();
        let events = 0;
        tracker.OnGlobalMouseUp = tracker.OnGlobalMouseMove = tracker.OnScrollParentScroll = () => events++;
        tracker.m_refOuter = {current: {win: target}};
        tracker.m_refSortableContainer = {current: null};
        tracker.m_resizeObserver = {unobserve: () => { throw new Error("Missing element"); }};
        tracker.props = {scrollElement: scroll};
        tracker.StartGlobalMouseTracking();
        target.dispatchEvent(new Event("mouseup"));
        tracker.m_refOuter.current = null;
        tracker.StopGlobalMouseTracking();
        tracker.StopGlobalMouseTracking();
        target.dispatchEvent(new Event("mouseup"));
        target.dispatchEvent(new Event("mousemove"));
        scroll.dispatchEvent(new Event("scroll"));
        events === 1;
        """#
        let patch = LoopbackAssets.repairShowcaseListenerCleanup(source)
        #expect(patch != source)
        #expect(LoopbackAssets.repairShowcaseListenerCleanup(patch) == patch)
        let context = try #require(JSContext())
        // JavaScriptCore lacks the DOM's EventTarget. Supply just its listener
        // behavior to check that cleanup removes exactly what was registered.
        context.evaluateScript("""
            class Event { constructor(type) { this.type = type; } }
            class EventTarget {
              listeners = new Map();
              addEventListener(type, fn) { this.listeners.set(type, fn); }
              removeEventListener(type, fn) {
                if (this.listeners.get(type) === fn) this.listeners.delete(type);
              }
              dispatchEvent(event) { this.listeners.get(event.type)?.(); }
            }
            """)
        #expect(context.evaluateScript(patch)?.toBool() == true)
    }

    @Test
    func `an origin comparison becomes this server's own origin`() {
        let source = #"k(e,"https://steamloopback.host")?"https://steamloopback.host":""#
        let origin = LoopbackAssets.pageOrigin
        let rewritten = LoopbackAssets.rewritten(source)
        #expect(rewritten == #"k(e,"\#(origin)")?"\#(origin)":""#)
        #expect(!rewritten.contains(LoopbackAssets.pathPrefix))
    }

    @Test
    func `a post message target origin keeps matching the page`() {
        let source = #"window.parent.postMessage(e,"https://steamloopback.host")"#
        #expect(
            LoopbackAssets.rewritten(source)
                == #"window.parent.postMessage(e,"\#(LoopbackAssets.pageOrigin)")"#,
        )
    }

    @Test
    func `a url moves under the loopback route`() {
        let prefix = LoopbackAssets.pageOrigin + LoopbackAssets.pathPrefix
        #expect(
            LoopbackAssets.rewritten(#"src:`https://steamloopback.host/windows/icon?handle=${t}`"#)
                == #"src:`\#(prefix)/windows/icon?handle=${t}`"#,
        )
        #expect(
            LoopbackAssets.rewritten(#"return"https://steamloopback.host/"+e"#)
                == #"return"\#(prefix)/"+e"#,
        )
    }

    @Test
    func `a url built from an interpolated path keeps the route`() {
        // `BuildCachedLibraryAssetURL` returns a rooted path, so the literal
        // ends at the host with no slash of its own — and is still a URL.
        let prefix = LoopbackAssets.pageOrigin + LoopbackAssets.pathPrefix
        #expect(
            LoopbackAssets.rewritten(#"`https://steamloopback.host${a.B7.Build(e)}`"#)
                == #"`\#(prefix)${a.B7.Build(e)}`"#,
        )
    }

    @Test
    func `text without the client origin is returned unchanged`() {
        let source = "export const host = \"https://store.steampowered.com\";"
        #expect(LoopbackAssets.rewritten(source) == source)
    }

    @Test
    func `the account's files are withheld from the loopback route`() {
        #expect(!LoopbackAssets.isServable("/config/config.vdf"))
        #expect(!LoopbackAssets.isServable("/config/loginusers.vdf"))
        #expect(!LoopbackAssets.isServable("/ssfn123"))
        #expect(!LoopbackAssets.isServable("/registry.vdf"))
        #expect(!LoopbackAssets.isServable("/userdata/1234/config/localconfig.vdf"))
        #expect(!LoopbackAssets.isServable("/logs/connection_log.txt"))
    }

    @Test
    func `the withheld files stay withheld however the path is spelled`() {
        #expect(!LoopbackAssets.isServable("/CONFIG/config.vdf"))
        #expect(!LoopbackAssets.isServable("/%63onfig/config.vdf"))
        #expect(!LoopbackAssets.isServable("/public/../config/config.vdf"))
        #expect(!LoopbackAssets.isServable("/public/%2E%2E/ssfn123"))
        #expect(!LoopbackAssets.isServable("//ssfn123"))
    }

    @Test
    func `a url the bundle prefixed twice comes back to its path`() {
        let route = LoopbackAssets.pageOrigin + LoopbackAssets.pathPrefix
        #expect(LoopbackAssets.unprefixed("/\(route)/screenshots/310360/screenshots/1.jpg")
            == "/screenshots/310360/screenshots/1.jpg")
        #expect(LoopbackAssets.unprefixed("/\(route)/\(route)/public/a.png") == "/public/a.png")
        #expect(LoopbackAssets.unprefixed("/screenshots/1.jpg") == "/screenshots/1.jpg")
    }

    @Test
    func `the client's own endpoints are asked of the client`() {
        #expect(LoopbackAssets.isClientSynthesized("/screenshots/382744611/760/remote/698780/screenshots/1.jpg"))
        #expect(LoopbackAssets.isClientSynthesized("/gamerecordings/timelines/abc.json"))
        #expect(LoopbackAssets.isClientSynthesized("/overlays/thumbnail"))
        #expect(!LoopbackAssets.isClientSynthesized("/public/images/avatar.png"))
    }

    @Test
    func `both forms of client image URLs resolve to Steam rather than disk`() {
        let hash = "fef49e7fa7e1997310d705b2a6158ff8dc1cdfeb"
        let paths = ["", "_medium", "_full"].map { "/clientassets/avatars/" + hash + $0 + ".jpg" }
            + ["/clientassets/achievements/440/" + hash + ".jpg"]
        for path in paths {
            #expect(LoopbackAssets.loopbackPath(for: path) == path)
            #expect(LoopbackAssets.loopbackPath(for: LoopbackAssets.pathPrefix + path) == path)
            #expect(LoopbackAssets.isClientSynthesized(path))
        }
        #expect(LoopbackAssets.loopbackPath(for: "/public/images/avatar.png") == nil)
        #expect(LoopbackAssets.loopbackPath(for: "/clientassets/avatars-other/test.jpg") == nil)
        #expect(!LoopbackAssets.isClientSynthesized("/clientassets/avatars/%2e%2e/config"))
        #expect(!LoopbackAssets.isClientSynthesized("/clientassets/achievements/..%5Cconfig"))
    }

    @Test
    func `relative and rewritten virtual resources share the client route`() {
        for path in [
            "/assets/730/markers.svg", "/clientassets/libraryhero/730/library_hero_schinese.jpg",
            "/clientassets/libraryheroblur/730/library_hero_blur.jpg", "/custom_fonts/clientui.uifont",
            "/steaminputuservirtualmenuicon/ghost.png", "/appcontrollericons730/set/icon.png",
            "/appdetails/730.json", "/appdetails/achievement_progress.json", "/cloudstorage/cloud-storage-namespaces.json",
            "/cloudstorage/cloud-storage-namespace-1.modified.json", "/gamenotes/notes.png",
            "/uioverrides/movies/startup.webm", "/systemreports/1",
        ] {
            #expect(LoopbackAssets.loopbackPath(for: path) == path)
            #expect(LoopbackAssets.loopbackPath(for: LoopbackAssets.pathPrefix + path) == path)
            #expect(LoopbackAssets.isClientSynthesized(path))
        }
        for path in [
            "/clientassets/other/test", "/appdetails/config.json", "/cloudstorage/other.json",
            "/custom_fonts/other.ttf", "/appcontrollericons-other/icons/a.png", "/assets/%2e%2e/config",
            "/assets/..%5Cconfig", "/gamenotes/%252e%252e/data", "//assets/path",
        ] {
            #expect(!LoopbackAssets.isClientSynthesized(path))
            #expect(LoopbackAssets.loopbackPath(for: path) == nil)
        }
    }

    @Test
    func `a client endpoint's head does not carry a path out of it`() {
        #expect(!LoopbackAssets.isClientSynthesized("/screenshots/../config/loginusers.vdf"))
        #expect(!LoopbackAssets.isClientSynthesized("/gamerecordings/%2e%2e/userdata/1/config/localconfig.vdf"))
        #expect(!LoopbackAssets.isClientSynthesized("/screenshots/%2E%2E%2Fssfn123"))
        #expect(!LoopbackAssets.isClientSynthesized("/screenshots/./a.jpg"))
        #expect(!LoopbackAssets.isClientSynthesized("/screenshots/..%5Cconfig%5Cconfig.vdf"))
    }

    @Test
    func `the UI's assets are served`() {
        #expect(LoopbackAssets.isServable("/public/images/avatar.png"))
        #expect(LoopbackAssets.isServable("/steamui/css/library.css"))
        #expect(LoopbackAssets.isServable("/assets/12345/header.jpg"))
    }

    @Test
    func `the rewrite cache tells same-named files in different directories apart`() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let steamui = LoopbackAssets.cacheKey(path: "/steam/steamui/main.js", size: 10, modified: date)
        let tenfoot = LoopbackAssets.cacheKey(path: "/steam/tenfoot/main.js", size: 10, modified: date)
        #expect(steamui.family != tenfoot.family)
        #expect(steamui.name != tenfoot.name)
        #expect(steamui.name.hasPrefix(steamui.family))
    }

    @Test
    func `one file's cache family is never the prefix of another's`() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let chunk = LoopbackAssets.cacheKey(path: "/steam/steamui/chunk.js", size: 1, modified: date)
        let numbered = LoopbackAssets.cacheKey(path: "/steam/steamui/chunk-123.js", size: 1, modified: date)
        #expect(!numbered.name.hasPrefix(chunk.family))
        #expect(!chunk.name.hasPrefix(numbered.family))
    }
}
