import AgentKit
import Foundation
import Testing

struct AgentPresetTests {
    @Test func eachPresetIsFoundByItsOwnID() {
        #expect(Set(AgentPreset.all.map(\.id)).count == AgentPreset.all.count)
        for preset in AgentPreset.all {
            #expect(AgentPreset.withID(preset.id) == preset)
            #expect(!preset.command.isEmpty)
        }
        #expect(AgentPreset.withID("unknown") == nil)
        #expect(AgentPreset.withID(nil) == nil)
    }

    /// An unpinned adapter would change under the app without a release.
    @Test func adaptersRunAtAPinnedVersion() throws {
        for preset in AgentPreset.all where preset.command.first == "npx" {
            let package = try #require(preset.command.last)
            #expect(package.contains(#/@\d+\.\d+\.\d+$/#), "\(package)")
        }
    }

    @Test func onlyAgentsWithAnAdapterAreInTheRegistry() {
        #expect(AgentPreset.claude.registryID == "claude-acp")
        #expect(AgentPreset.codex.registryID == "codex-acp")
        #expect(AgentPreset.omp.registryID == nil)
    }

    @Test func isInstalledWhenAFolderOfThePathHasTheProgram() throws {
        let folder = try TemporaryFolder()
        let path = "/nowhere:\(folder.url.path)"
        #expect(!AgentPreset.omp.isInstalled(path: path))
        #expect(!AgentPreset.omp.isInstalled(path: nil))
        try folder.write("", to: "omp")
        #expect(!AgentPreset.omp.isInstalled(path: path), "a file that can't be run is not the program")
        try folder.write("", to: "omp", permissions: 0o755)
        #expect(AgentPreset.omp.isInstalled(path: path))
    }
}
