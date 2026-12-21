import Foundation
import os

/// Where an agent's own error output goes: one file per agent, overwritten each time the agent starts.
public enum AgentLog {
    /// The app using AgentKit: names its log folder and introduces it to agents.
    public static var appName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? ProcessInfo.processInfo.processName
    }

    /// `~/Library/Logs/<app>/<agent>.log`.
    public static func url(for agentID: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/\(appName)/\(agentID).log")
    }

    /// The first thing the agent printed, which usually says why it stopped.
    public static func firstLine(for agentID: String) -> String? {
        guard let text = try? String(contentsOf: url(for: agentID), encoding: .utf8) else { return nil }
        return text.split(whereSeparator: \.isNewline).first.map(String.init)
    }

    /// Starts, stops and stray output of agent processes: `log show --predicate 'category == "agent"'`.
    static let events = Logger(subsystem: Bundle.main.bundleIdentifier ?? appName, category: "agent")

    /// Starts the agent and notes when it exits, so an agent that dies quietly leaves a trace.
    package static func run(_ process: Process) throws {
        let name = process.arguments?.first ?? "agent"
        process.terminationHandler = { process in
            // Only words for the log. muter:disable
            let how = process.terminationReason == .uncaughtSignal ? "signal" : "status"
            events.notice(
                "\(name, privacy: .public) \(process.processIdentifier) exited, \(how, privacy: .public) \(process.terminationStatus)"
            )
        }
        // muter:enable
        try process.run()
        events.notice(
            "\(name, privacy: .public) \(process.processIdentifier) started in \(process.currentDirectoryURL?.path ?? "~", privacy: .public)"
        )
    }

    /// A line on stdout that isn't the JSON protocol, such as a sign-in or crash message.
    package static func stray(_ line: String) {
        guard !line.hasPrefix("{"), !line.isEmpty else { return }
        events.notice("stray output: \(line, privacy: .public)")
    }

    /// An empty log to write to, or nowhere when it can't be made.
    package static func handle(for url: URL?) -> FileHandle {
        guard let url else { return .nullDevice }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        return (try? FileHandle(forWritingTo: url)) ?? .nullDevice
    }
}

/// The agent's process has exited; whatever it printed is in its log.
public struct AgentStopped: Error {
    public init() {}
}
