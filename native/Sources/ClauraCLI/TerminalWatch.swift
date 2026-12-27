import ClauraKit
import ClauraScan
import ClauraTransport
import Darwin
import Foundation

/// Follows every open terminal of any application and reports its agent's
/// activity to the engine. Heartbeats use the same terminal identifier as the
/// agent hooks, so a terminal with hooks gets their detail on one session.
struct TerminalWatch {
    let store: AtmosphereStore
    /// A busy agent above this share of one core counts as working.
    var threshold = 0.03
    /// Working persists this long after the last busy sample.
    var hold = 5.0

    private struct Track {
        var pid: Int32
        var cpu: Double
        var sampled: Double
        var lastBusy = -Double.infinity
        var sent: SonicEvent.Kind?
        var group: String
    }

    func run(interval: Double = 2) async -> Never {
        var tracks: [String: Track] = [:]
        signal(SIGPIPE, SIG_IGN)
        while true {
            let now = ProcessInfo.processInfo.systemUptime
            let rules = store.rules()
            let table = TerminalScan.processes()
            let children = Dictionary(grouping: table, by: \.ppid)
            var seen: Set<String> = []
            for terminal in TerminalScan.terminals(from: table) {
                let mode = rules.mode(for: terminal.app)
                let pid: Int32? = switch mode {
                case "agents": terminal.agent == nil ? nil : terminal.pid
                case "commands": terminal.pid
                default: nil
                }
                guard let pid else { continue }
                seen.insert(terminal.id)
                let cpu = TerminalScan.groupCPU(pid, in: table, children: children)
                var track = tracks[terminal.id].flatMap { $0.pid == pid ? $0 : nil }
                    ?? Track(pid: pid, cpu: cpu, sampled: now, group: terminal.app)
                let elapsed = now - track.sampled
                if elapsed > 0.2 {
                    if (cpu - track.cpu) / elapsed >= threshold { track.lastBusy = now }
                    track.cpu = cpu
                    track.sampled = now
                }
                let kind: SonicEvent.Kind = now - track.lastBusy < hold ? .active : .waiting
                // Heartbeats keep the lease alive; only a busy agent wakes the engine.
                send(SonicEvent(kind, id: terminal.id, group: terminal.app), start: kind == .active)
                track.sent = kind
                tracks[terminal.id] = track
            }
            for (id, track) in tracks where !seen.contains(id) {
                send(SonicEvent(.end, id: id, group: track.group), start: false)
                tracks[id] = nil
            }
            // On battery, look half as often.
            try? await Task.sleep(for: .seconds(Power.saving ? interval * 2 : interval))
        }
    }

    private func send(_ event: SonicEvent, start: Bool) {
        guard let data = try? JSONEncoder().encode(event) else { return }
        if !start {
            _ = ClauraTransport.send(data)
            return
        }
        try? AgentEvents.dispatch(event, start: true)
    }
}

/// Installs the watcher as a per-user launch agent so it follows terminals
/// without the Studio window open.
enum WatchAgent {
    static let label = "org.claura.watch"

    static var plist: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static func connect(engine: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        let body: [String: Any] = [
            "Label": label,
            "ProgramArguments": [engine.path, "watch"],
            "RunAtLoad": true,
            "KeepAlive": true,
            "ProcessType": "Background",
            "LowPriorityIO": true,
            "Nice": 5,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0)
        _ = launchctl(["bootout", "gui/\(getuid())/\(label)"])
        try data.write(to: plist, options: .atomic)
        guard launchctl(["bootstrap", "gui/\(getuid())", plist.path]) == 0 else { throw Atmosphere.Failure.unavailable }
    }

    static func disconnect() throws {
        _ = launchctl(["bootout", "gui/\(getuid())/\(label)"])
        if FileManager.default.fileExists(atPath: plist.path) { try FileManager.default.removeItem(at: plist) }
    }

    private static func launchctl(_ args: [String]) -> Int32 {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        child.arguments = args
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        do { try child.run() } catch { return -1 }
        child.waitUntilExit()
        return child.terminationStatus
    }
}
