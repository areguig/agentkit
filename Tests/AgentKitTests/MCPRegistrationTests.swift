import Foundation
import Testing

@testable import AgentKit

private let server = URL(string: "http://127.0.0.1:1/mcp")!

struct OmpRegistrationTests {
    private let folder: TemporaryFolder

    init() throws {
        folder = try TemporaryFolder()
    }

    private func servers(in file: URL) throws -> [String: [String: Any]] {
        let document = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        return try #require(document?["mcpServers"] as? [String: [String: Any]])
    }

    @Test func keepsWhatItDidNotWriteAndRemovesOnlyItsOwn() throws {
        let file = try folder.write(#"{"$schema": "x", "mcpServers": {"other": {"command": "o"}}}"#, to: "mcp.json")
        let omp = MCPRegistration.Omp(name: "app", file: file)
        #expect(!omp.isConnected)

        try omp.connect(url: server, token: "t", timeoutSeconds: 60)
        #expect(omp.isConnected)
        let document = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        #expect(document?["$schema"] as? String == "x")
        let entry = try #require(try servers(in: file)["app"])
        #expect(entry["type"] as? String == "http")
        #expect(entry["url"] as? String == "http://127.0.0.1:1/mcp")
        #expect(entry["timeout"] as? Int == 60_000)
        #expect(entry["headers"] as? [String: String] == ["Authorization": "Bearer t"])

        try omp.disconnect()
        #expect(try servers(in: file).keys.sorted() == ["other"])
    }

    @Test func createsTheConfigForThisUserOnly() throws {
        let file = folder.url.appending(path: "agent/mcp.json")
        try MCPRegistration.Omp(name: "app", file: file).connect(url: server, token: "t")
        #expect(try servers(in: file)["app"]?["timeout"] == nil)
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
    }

    @Test(arguments: ["[]", #"{"mcpServers": []}"#, "not json"])
    func leavesAFileItDoesNotUnderstandAlone(_ text: String) throws {
        let file = try folder.write(text, to: "mcp.json")
        let omp = MCPRegistration.Omp(name: "app", file: file)
        #expect(throws: (any Error).self) { try omp.connect(url: server, token: "t") }
        #expect(!omp.isConnected)
        #expect(try String(contentsOf: file, encoding: .utf8) == text)
    }

    @Test func writesThroughASymlink() throws {
        let real = try folder.write("{}", to: "real.json")
        let link = folder.url.appending(path: "mcp.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        try MCPRegistration.Omp(name: "app", file: link).connect(url: server, token: "t")
        #expect(try servers(in: real)["app"] != nil)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == real.path)
    }

    @Test func disconnectingWhatIsNotThereWritesNothing() throws {
        let file = folder.url.appending(path: "mcp.json")
        try MCPRegistration.Omp(name: "app", file: file).disconnect()
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ClaudeCodeRegistrationTests {
    private let folder: TemporaryFolder
    private let claude: MCPRegistration.ClaudeCode

    /// A stand-in for the CLI: notes what it's asked, and knows a server once it was added.
    init() throws {
        folder = try TemporaryFolder()
        try folder.write(
            """
            #!/bin/sh
            cd "\(folder.url.path)"
            echo "$*" >> calls
            case "$2" in
            get) test -e added ;;
            add) touch added ;;
            remove) rm added 2>/dev/null || { echo "No such server" >&2; exit 1; } ;;
            esac
            """, to: "fake-cli", permissions: 0o755)
        claude = MCPRegistration.ClaudeCode(
            name: "app", command: "fake-cli", environment: ["PATH": "\(folder.url.path):/usr/bin:/bin"])
    }

    private var calls: [String] {
        get throws {
            try String(contentsOf: folder.url.appending(path: "calls"), encoding: .utf8).split(separator: "\n").map(String.init)
        }
    }

    private let add = "mcp add --scope user --transport http app http://127.0.0.1:1/mcp --header Authorization: Bearer t"

    @Test func addsTheServerForEverySessionOfTheUser() async throws {
        #expect(await !claude.isConnected())
        try await claude.connect(url: server, token: "t")
        #expect(await claude.isConnected())
        #expect(try calls == ["mcp get app", "mcp get app", add, "mcp get app"])
    }

    @Test func connectingAgainReplacesTheServer() async throws {
        try await claude.connect(url: server, token: "t")
        try await claude.connect(url: server, token: "t")
        #expect(try calls.suffix(3) == ["mcp get app", "mcp remove --scope user app", add])
    }

    @Test func aFailureTellsWhatTheCLISaid() async throws {
        let failure = await #expect(throws: MCPRegistration.Failure.self) { try await claude.disconnect() }
        #expect(failure?.localizedDescription == "No such server")
    }

    @Test func isInstalledWhenTheCommandRuns() async {
        #expect(await MCPRegistration.isInstalled("fake-cli", environment: claude.environment))
        #expect(await !MCPRegistration.isInstalled("no-such-cli", environment: claude.environment))
    }
}
