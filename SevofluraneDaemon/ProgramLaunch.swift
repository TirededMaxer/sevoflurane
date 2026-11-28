import Foundation

/// Why `/program/launch` started nothing, which decides its HTTP status.
enum ProgramLaunchRefusal: Error, Equatable {
    /// No such program, or its file is gone: 404.
    case missing(String)
    /// It is starting or running already, so this request is the extra
    /// click: 409, which the app treats as done rather than failed.
    case busy(String)
    /// It could not be started: 500.
    case failed(String)

    var reason: String {
        switch self {
        case let .missing(reason), let .busy(reason), let .failed(reason): reason
        }
    }

    var status: Int {
        switch self {
        case .missing: 404
        case .busy: 409
        case .failed: 500
        }
    }
}

/// Starting a Windows program Steam knows nothing about: the daemon is its
/// parent, as for every bottle process.
extension BottleSupervisor {
    /// How long a spawned program has to appear in `pgrep` before a new request
    /// for it is taken as a new launch rather than the extra click.
    static let spawnSettles: Duration = .seconds(60)

    /// Starts an adopted Windows program, its env files written first and the
    /// app told just before the spawn. Every launch of an added program that
    /// the helper makes passes here, whoever asked, so the notice is where the
    /// app opens the run of each.
    func launchProgram(
        id: Int, renderer explicit: Renderer? = nil,
    ) async -> Result<ProgramLaunchReply, ProgramLaunchRefusal> {
        guard let program = AdoptedPrograms.program(id) else {
            return .failure(.missing("no adopted program with id \(id)"))
        }
        guard program.exists else {
            return .failure(.missing("\(program.url.lastPathComponent) is no longer at \(program.path)"))
        }
        let name = program.url.lastPathComponent
        // Mark before the first await so repeated clicks start only one program.
        guard programsStarting.insert(id).inserted else {
            note("\(name) is already starting; this request starts nothing")
            return .failure(.busy("\(name) is already starting"))
        }
        defer { programsStarting.remove(id) }
        if let spawnedAt = programsSpawnedAt[id] {
            if ContinuousClock.now - spawnedAt < Self.spawnSettles, await !Self.isRunning(name) {
                note("\(name) was started \(Int((ContinuousClock.now - spawnedAt).components.seconds)) s ago and has not appeared yet; this request starts nothing")
                return .failure(.busy("\(name) is still starting"))
            }
            programsSpawnedAt[id] = nil
        }
        await prepareLaunch(appID: id)
        stageGraphics(for: name, renderer: explicit, appID: id)
        programsSpawnedAt[id] = .now
        let logOffset = KernelDriverFailure.size()
        ConfigMaterializer.materialize(bottle: SteamBottle.name, prefix: SteamBottle.root)
        let launched = await announceStart(of: name, id: id)
        await ClientLifecycle.launchInBottle(AdoptedPrograms.invocation(program))
        note("started \(program.url.lastPathComponent) in \(SteamBottle.name)")
        watchForKernelDriverFailure(name, id: id, from: logOffset)
        return .success(launched)
    }

    /// Tells the app the program's process is about to be spawned
    /// (``AppLink/announceProgramStart(programID:)``). Called once per launch,
    /// after every refusal a launch can meet and before its spawn.
    private func announceStart(of name: String, id: Int) async -> ProgramLaunchReply {
        let recorded = await app.announceProgramStart(programID: id)
        if !recorded {
            note(
                app.isAttached
                    ? "Sevoflurane did not take the notice that \(name) is starting; this run has no record"
                    : "Sevoflurane is not running, so this run of \(name) has no record",
            )
        }
        return ProgramLaunchReply(recorded: recorded)
    }

    /// Reads Wine's log for a minute after a program starts. A kernel driver
    /// that failed to load while nothing of the program drew is noted, and
    /// the app explains it.
    private func watchForKernelDriverFailure(_ exe: String, id: Int, from offset: UInt64) {
        Task(name: "Watch \(exe) for a kernel driver failure") {
            guard let driver = await KernelDriverFailure.watch(from: offset, program: exe) else { return }
            note("\(exe) showed no window; it tried to load the kernel driver \(driver), which Wine cannot load")
            await app.announceKernelDriverFailure(programID: id, driver: driver)
        }
    }

    /// Whether a Windows program of that file name runs anywhere on this Mac.
    static func isRunning(_ name: String) async -> Bool {
        await !pids(named: name).isEmpty
    }

    static func pids(named name: String) async -> [pid_t] {
        let listing = await Subprocess.run("/usr/bin/pgrep", WineProcessList.pgrepArguments).output
        return WineProcessList.pids(named: name, inPgrepLong: listing)
    }

    /// Runs one Windows program to completion in the bottle and answers what
    /// it printed — the "run once" path, which records nothing.
    func runProgram(_ url: URL, arguments: [String], timeout: Duration) async
        -> (status: Int32?, output: String) {
        ConfigMaterializer.materialize(bottle: SteamBottle.name, prefix: SteamBottle.root)
        return await ClientLifecycle.runInBottle(
            Self.onceInvocation(url, arguments: arguments), timeout: timeout,
        )
    }

    /// Starts one Windows program and returns as soon as it is spawned — a
    /// game played once, which has no useful exit to wait for.
    func startProgram(_ url: URL, arguments: [String]) async {
        ConfigMaterializer.materialize(bottle: SteamBottle.name, prefix: SteamBottle.root)
        await ClientLifecycle.launchInBottle(Self.onceInvocation(url, arguments: arguments))
        note("started \(url.lastPathComponent) in \(SteamBottle.name)")
    }

    /// The argument list for a program that has no record of its own.
    private static func onceInvocation(_ url: URL, arguments: [String]) -> [String] {
        AdoptedPrograms.invocation(AdoptedProgram(
            path: url.standardizedFileURL.path, arguments: arguments,
            bottle: SteamBottle.name, kind: ProgramKind.program, addedAt: .now,
        ))
    }

    /// Readies a launch before its graphics are staged and its process
    /// spawned (``LaunchPreparation``). A first launch's fixes are said in
    /// the event log here and in a notification by the app.
    func prepareLaunch(appID: Int) async {
        let fixes = await LaunchPreparation.prepare(appID: appID) { EventLog.enqueue(.client, $0) }
        guard let fixes else { return }
        let name = GameConfig.game(appID).name ?? SharedGames.installed(appID: appID)?.name ?? "App \(appID)"
        note(fixes.logLine(appID: appID, name: name))
        Task(name: "Announce app \(appID)'s fixes") { await app.announceFixesApplied(appID: appID) }
    }

    /// Stages the renderer a launch asked for, which holds the bottle until
    /// the program's run ends; a program outside Steam has its own process
    /// tree, so no client restart is needed.
    private func stageGraphics(for name: String, renderer explicit: Renderer?, appID: Int) {
        let desired = BottleGraphics.rendererToStage(forApp: appID, explicit: explicit)
        guard let desired, desired != BottleGraphics.currentSelection().renderer else { return }
        do {
            try BottleGraphics.beginLaunchRenderer(desired, forApp: appID)
        } catch {
            note("could not set \(desired.label) for \(name): \(error)")
            return
        }
        if let staged = BottleGraphics.stagingNote(BottleGraphics.reconcileManagedTree()) {
            note(staged)
        }
        watchLaunchRenderer()
    }

    /// Watches the game a launch moved the bottle's renderer for
    /// (``BottleGraphics/LaunchRenderer``) and hands the bottle back once the
    /// game's processes are gone. One watch at a time: it follows the record,
    /// so a second launch's renderer is picked up by the watch already running.
    func watchLaunchRenderer() {
        guard launchRendererWatch == nil, BottleGraphics.launchRendererInFlight() != nil else { return }
        launchRendererWatch = Task(name: "Hand the bottle back its renderer") { [weak self] in
            let clock = ContinuousClock()
            var watched: BottleGraphics.LaunchRenderer?
            var seenRunning = false
            var since = clock.now
            while !Task.isCancelled {
                // A choice made in Settings or by the CLI clears the record.
                guard let inFlight = BottleGraphics.launchRendererInFlight() else { break }
                if inFlight != watched {
                    watched = inFlight
                    seenRunning = false
                    since = clock.now
                }
                let running = await !GameEnding.processes(ofApp: inFlight.appID).isEmpty
                seenRunning = seenRunning || running
                if BottleGraphics.launchRunIsOver(
                    running: running, seenRunning: seenRunning, waited: clock.now - since,
                ) {
                    if let note = BottleGraphics.endLaunchRenderer(afterRunOf: inFlight.appID) {
                        EventLog.shared.log(.client, note)
                    }
                    break
                }
                try? await Task.sleep(for: .seconds(5))
            }
            self?.launchRendererWatch = nil
        }
    }

    private func note(_ message: String) {
        EventLog.shared.log(.client, message)
    }
}
