import Foundation
import Testing

@testable import AgentKitACP

struct ACPWireTests {
    private func decode<T: Decodable>(_ json: String, as: T.Type = T.self) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    private func update(_ json: String) throws -> ACPWire.SessionUpdate { try decode(json) }

    @Test(arguments: [
        ("read", "read a file"), ("edit", "edit a file"), ("delete", "delete a file"), ("move", "move a file"),
        ("search", "search"), ("execute", "run a command"), ("fetch", "fetch from the web"), ("switch_mode", "switch modes"),
        ("think", "use a tool"),
    ])
    func eachKindOfToolHasItsWords(_ kind: String, _ words: String) throws {
        let call: ACPWire.PermissionRequest.ToolCall = try decode(#"{"toolCallId":"t","kind":"\#(kind)"}"#)
        #expect(call.spokenAction == words)
    }

    @Test func aToolsArgumentsBecomeCompactText() throws {
        let input = #"{"n":1.5,"b":true,"a":[null,"x"]}"#
        #expect(
            try update(#"{"sessionUpdate":"tool_call","toolCallId":"t","title":"T","rawInput":\#(input)}"#)
                == .toolCall(id: "t", title: "T", input: #"{"a":[null,"x"],"b":true,"n":1.5}"#))
        #expect(
            try update(#"{"sessionUpdate":"tool_call","toolCallId":"t","title":"T","rawInput":"ls"}"#)
                == .toolCall(id: "t", title: "T", input: "ls"))
    }

    @Test func aToolsOutputIsItsTextBlocksOnly() throws {
        let content = #"""
            [{"type":"content","content":{"type":"text","text":"one"}},{"type":"diff","path":"/a","newText":"x"},
             {"type":"content","content":{"type":"text","text":"two"}}]
            """#
        #expect(
            try update(#"{"sessionUpdate":"tool_call_update","toolCallId":"t","status":"completed","content":\#(content)}"#)
                == .toolCallUpdate(id: "t", status: "completed", output: "one\ntwo"))
    }

    /// Newer agents send updates and content this client doesn't know; they must not break the session.
    @Test(arguments: [
        #"{"sessionUpdate":"something_new","x":1}"#,
        #"{"sessionUpdate":"agent_message_chunk","content":{"type":"image","data":""}}"#,
        #"{"sessionUpdate":"agent_thought_chunk","content":{"type":"image","data":""}}"#,
    ])
    func whatItDoesNotKnowIsSkipped(_ json: String) throws {
        #expect(try update(json) == .other)
    }

    @Test func togglesAreLeftOutOfTheOptions() throws {
        let result: ACPWire.ConfigOptionsResult = try decode(#"{"configOptions":\#(FakeAgent.options)}"#)
        #expect(result.configOptions.map(\.id) == ["model", "effort"])
        #expect(result.configOptions.last?.values.map(\.value) == ["low", "high"])
    }

    @Test func resumingNeedsTheAgentToOfferIt() throws {
        let offers: ACPWire.AgentCapabilities = try decode(#"{"sessionCapabilities":{"resume":{}}}"#)
        #expect(offers.canResume)
        let silent: ACPWire.AgentCapabilities = try decode(#"{"sessionCapabilities":{}}"#)
        #expect(!silent.canResume)
    }
}
