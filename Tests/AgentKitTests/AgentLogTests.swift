import Foundation
import Testing

@testable import AgentKit

struct AgentLogTests {
    @Test func readsTheFirstLineOfAnAgentsLog() throws {
        let id = "test-\(UUID().uuidString)"
        let url = AgentLog.url(for: id)
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = AgentLog.handle(for: url)
        try handle.write(contentsOf: Data("No default model selected.\n\nMore help.\n".utf8))
        try handle.close()
        #expect(AgentLog.firstLine(for: id) == "No default model selected.")
        #expect(AgentLog.firstLine(for: "missing-\(UUID().uuidString)") == nil)
    }

    @Test func aLogStartsEmptyInAFolderMadeForIt() throws {
        let folder = try TemporaryFolder()
        let log = folder.url.appending(path: "logs/agent.log")
        for text in ["first run, long", "second"] {
            let handle = AgentLog.handle(for: log)
            try handle.write(contentsOf: Data(text.utf8))
            try handle.close()
        }
        #expect(try String(contentsOf: log, encoding: .utf8) == "second")
    }

    @Test func withoutAPlaceToWriteTheOutputGoesNowhere() throws {
        let folder = try TemporaryFolder()
        let notAFolder = try folder.write("", to: "file")
        #expect(AgentLog.handle(for: nil) === FileHandle.nullDevice)
        #expect(AgentLog.handle(for: notAFolder.appending(path: "agent.log")) === FileHandle.nullDevice)
    }
}
