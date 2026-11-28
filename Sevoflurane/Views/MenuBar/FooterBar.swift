import AppKit
import Propofol
import SwiftUI

/// The popover's bottom bar: the app's own state on the left — debug mode and the way
/// back from a client that gave up — the renderer the games run on in the middle, and the app's
/// controls on the right.
///
/// Every action that isn't a universal glyph carries its name: reload and restart live in the
/// actions menu, as words. What stays iconic is the pair every menu-bar app draws the same way —
/// the gear and the close box.
struct FooterBar: View {
    let host: SteamWebHost
    let supervisor: ClientSupervisor
    /// While the first-run assistant is unfinished there is no client to
    /// report on or restart, and nothing configured for Settings to change:
    /// the bar keeps Quit.
    var isSettingUp = false
    /// The renderer switch; absent while setup is unfinished.
    var graphics: GraphicsStore?
    /// The ✕: asks first (``QuitConfirmation``), because quitting takes Steam
    /// and a running game down.
    var onQuit: () -> Void = { NSApplication.shared.terminate(nil) }
    @AppStorage(StreamerMode.isOnKey, store: Preferences.shared) private var streamerMode = false

    private static var versionString: String {
        AppVersion.displayed(from: Bundle.main.infoDictionary, fallback: "0.0")
    }

    var body: some View {
        // One `GlassEffectContainer` over the whole bar, so the chips and glyph buttons
        // sample one material. Zero blend distance, because the controls sit closer than any
        // nonzero spacing allows before their glass pools.
        GlassEffectContainer(spacing: 0) {
            HStack(spacing: Theme.Space.xs) {
                if hasGivenUp, !isSettingUp {
                    Button("Recovery…") {
                        NSApp.sendAction(#selector(AppDelegate.showRecovery(_:)), to: nil, from: nil)
                    }
                    .buttonStyle(.footerChip)
                    .help("Open Recovery settings to restart or repair Steam, or save a report.")
                }
                DebugChip()
                if let graphics, !isSettingUp {
                    RendererPicker(graphics: graphics)
                } else {
                    Spacer(minLength: 0)
                }
                if !isSettingUp {
                    actionsMenu
                    settingsButton
                }
                if isSettingUp {
                    // The bar's only control here, so it says what it does.
                    Button("Quit", action: onQuit)
                        .buttonStyle(.footerChip)
                        .keyboardShortcut("q")
                        .help("Quit Sevoflurane. Setup takes up where it stopped when it opens again.")
                } else {
                    FooterIconButton(String(localized: "Quit Sevoflurane"), systemImage: "xmark", action: onQuit)
                        .keyboardShortcut("q")
                        .help("Quit Sevoflurane and close Steam")
                }
            }
        }
    }

    private var hasGivenUp: Bool {
        if case .gaveUp = supervisor.health { true } else { false }
    }

    /// The gear, with a dot when the release feed has an engine or renderer version this Mac lacks.
    private var settingsButton: some View {
        let summary = UpdateSummary.shared.summary
        let label = summary.map { String(localized: "Settings — \($0)") } ?? String(localized: "Settings")
        return FooterIconButton(label, systemImage: "gearshape") {
            NSApp.sendAction(#selector(AppDelegate.showSettings(_:)), to: nil, from: nil)
        }
        .help(summary.map { Text(verbatim: $0) } ?? Text("Settings"))
        .overlay(alignment: .topTrailing) {
            if summary != nil {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 6, height: 6)
                    .allowsHitTesting(false)
            }
        }
    }

    /// `Menu` comes out narrower and darker than the glass circles however it is styled, so the
    /// visible control is a real `FooterIconButton` and the menu is a transparent layer over it
    /// that takes the click.
    private var actionsMenu: some View {
        FooterIconButton(String(localized: "More actions"), systemImage: "ellipsis") {}
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .overlay {
                Menu {
                    Button("Reload Steam UI", systemImage: "arrow.clockwise") { host.reload() }
                    Button("Restart Steam Client", systemImage: "arrow.triangle.2.circlepath") {
                        supervisor.restartNow()
                    }
                    // Steam restarts leave the fake Windows booted; this is
                    // the full machine reboot for when Windows itself is
                    // suspect.
                    Button("Restart Windows", systemImage: "power.circle") {
                        supervisor.restartWindowsNow()
                    }
                    Divider()
                    // The force rungs, for when a graceful restart is the
                    // thing that is stuck: kill now, no waiting, then come
                    // back clean.
                    Button("Force-Quit Steam", systemImage: "xmark.octagon", role: .destructive) {
                        supervisor.forceQuit(.steam)
                    }
                    Button(
                        "Force-Quit Everything", systemImage: "exclamationmark.octagon",
                        role: .destructive,
                    ) {
                        supervisor.forceQuit(.everything)
                    }
                    Divider()
                    Button("Open Event Log", systemImage: "doc.text") {
                        NSApp.sendAction(#selector(AppDelegate.showEventLog(_:)), to: nil, from: nil)
                    }
                    debugModeItem
                    Toggle(isOn: Binding(
                        get: { streamerMode },
                        set: { isOn in
                            StreamerMode.isOn = isOn
                            host.applyStreamerMode()
                        },
                    )) {
                        Label("Streamer Mode", systemImage: "eye.slash")
                    }
                    .help("Hides your Steam name, picture, wallet balance and friends in every Steam window, for recording and streaming.")
                    Divider()
                    Text("Version \(Self.versionString)")
                } label: {
                    Color.clear.contentShape(.rect)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .accessibilityLabel("More actions")
            }
            .help("Reload, restart, and the event log")
    }

    /// The playtest switch, and, while a client is up, the restart that carries it to the
    /// client. The engine half is read at a program's start, so a running Steam keeps the
    /// channels it booted with.
    @ViewBuilder private var debugModeItem: some View {
        let debug = DebugModeSwitch.shared
        Toggle(isOn: Binding(get: { debug.isOn }, set: { debug.set($0) })) {
            Label("Debug Mode", systemImage: "ladybug")
        }
        // Whole literals: joined with `+` they become a `String`, which `help` shows unlocalized.
        .help(Engine.active.supportsEnvFiles
            ? Text("Logs library loads, renderer errors, and the engine's frame trail. Stops when the app quits.")
            : Text("Logs more of what Sevoflurane does. The engine's own logging needs Dormison. Stops when the app quits."))
        if debug.isOn, isClientUp {
            Button("Restart Steam to Apply Debug Mode") {
                supervisor.restartNow(reason: "debug mode")
            }
        }
    }

    /// Whether a client is running under the environment debug mode just changed.
    private var isClientUp: Bool {
        switch supervisor.health {
        case .healthy, .degraded, .waitingForSignIn: true
        case .starting, .launching, .restarting, .gaveUp, .paused: false
        }
    }
}

// MARK: - Debug chip

/// Shown only while debug mode is on; its tooltip carries the logs' sizes.
private struct DebugChip: View {
    var body: some View {
        let debug = DebugModeSwitch.shared
        if debug.isOn {
            Label("Debug", systemImage: "ladybug.fill")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .labelStyle(.titleAndIcon)
                .fixedSize()
                .help(debug.summary)
        }
    }
}

// MARK: - Quit confirmation

/// What the ✕ opens: a strip over the footer that says what quitting takes with it. The ✕
/// turns red and Cancel takes the gear's place, the shape every kageroumado menu-bar app quits
/// with (Adrafinil's).
struct QuitConfirmation: View {
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Quit Sevoflurane?")
                    .font(.system(.body, design: .rounded).weight(.semibold))
                Text("Steam and anything running in it close when Sevoflurane quits. For Steam problems, use the ⋯ menu to restart or open Recovery.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: Theme.Space.sm) {
                Spacer(minLength: 0)
                FooterIconButton(String(localized: "Cancel"), systemImage: "arrow.uturn.backward", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .help("Cancel")
                Button { NSApplication.shared.terminate(nil) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: Theme.footerControlHeight, height: Theme.footerControlHeight)
                        .contentShape(Circle())
                        .glassEffect(.regular.tint(.red).interactive(), in: Circle())
                }
                .buttonStyle(.plain)
                // Return, not ⌘Q: the ✕ under this strip holds ⌘Q, and it is what opened it.
                .keyboardShortcut(.defaultAction)
                .accessibilityLabel("Quit Sevoflurane")
                .help("Quit Sevoflurane and close Steam")
            }
        }
        .padding(Theme.Space.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard()
        // Takes the taps, so the footer under it cannot be reached.
        .contentShape(.rect)
    }
}
