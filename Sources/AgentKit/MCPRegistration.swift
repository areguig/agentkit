import Foundation

/// Registers an app's local MCP server in the config of the coding agents that can use it, under one name.
/// Use the same name everywhere: omp also reads Claude Code's servers and keeps only one of each name.
public enum MCPRegistration {
    /// Why it failed: what the command printed, or what's wrong with the config file.
    public struct Failure: LocalizedError {
        public let output: String
        public var errorDescription: String? { output }
    }

    /// omp: its user `mcp.json`, edited in place, keeping every other server.
    public struct Omp: Sendable {
        public let name: String
        public let file: URL

        public static let standardFile = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".omp/agent/mcp.json")

        public init(name: String, file: URL = standardFile) {
            (self.name, self.file) = (name, file)
        }

        public var isConnected: Bool { (try? servers())?[name] != nil }

        /// omp gives up on a tool call after 30 s unless told otherwise; `timeoutSeconds` raises that.
        public func connect(url: URL, token: String, timeoutSeconds: Int? = nil) throws {
            var all = try servers()
            var entry: [String: Any] = [
                "type": "http", "url": url.absoluteString, "headers": ["Authorization": "Bearer \(token)"],
            ]
            if let timeoutSeconds { entry["timeout"] = timeoutSeconds * 1000 }
            all[name] = entry
            try write(all)
        }

        public func disconnect() throws {
            var all = try servers()
            guard all.removeValue(forKey: name) != nil else { return }
            try write(all)
        }

        private func document() throws -> [String: Any] {
            guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
            return try object(JSONSerialization.jsonObject(with: Data(contentsOf: file)))
        }

        private func servers() throws -> [String: Any] {
            guard let servers = try document()["mcpServers"] else { return [:] }
            return try object(servers)
        }

        /// A file laid out some other way is left alone rather than overwritten.
        private func object(_ json: Any) throws -> [String: Any] {
            guard let object = json as? [String: Any] else { throw Failure(output: "\(file.path) isn't laid out as expected.") }
            return object
        }

        private func write(_ servers: [String: Any]) throws {
            var document = try document()
            document["mcpServers"] = servers
            // Through a symlink, as in a dotfiles folder, to the file it stands for.
            let target = file.resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONSerialization.data(
                withJSONObject: document,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try data.write(to: target, options: .atomic)
            // It holds a bearer token: for this user only.
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        }
    }

    /// Claude Code: through its own CLI, at user scope, so every session on this Mac gets the server.
    public struct ClaudeCode: Sendable {
        public let name: String
        /// The CLI, found on the login shell's PATH.
        public let command: String
        public let environment: [String: String]

        public init(name: String, command: String = "claude", environment: [String: String]) {
            (self.name, self.command, self.environment) = (name, command, environment)
        }

        public func isConnected() async -> Bool {
            (try? await run(["mcp", "get", name])) != nil
        }

        public func connect(url: URL, token: String) async throws {
            if await isConnected() { try await disconnect() }
            try await run([
                "mcp", "add", "--scope", "user", "--transport", "http", name, url.absoluteString,
                "--header", "Authorization: Bearer \(token)",
            ])
        }

        public func disconnect() async throws {
            try await run(["mcp", "remove", "--scope", "user", name])
        }

        @discardableResult
        private func run(_ arguments: [String]) async throws -> String {
            try await MCPRegistration.run(command, arguments, environment: environment)
        }
    }

    /// Whether `command` runs at all on the given PATH.
    public static func isInstalled(_ command: String, environment: [String: String]) async -> Bool {
        (try? await run(command, ["--version"], environment: environment)) != nil
    }

    /// Its output, or what it said when it failed.
    @discardableResult
    static func run(_ command: String, _ arguments: [String], environment: [String: String]) async throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [command] + arguments
        process.environment = environment
        let result = try await ProcessRun.run(process, includingErrors: true)
        guard result.status == 0 else { throw Failure(output: result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return result.output
    }
}
