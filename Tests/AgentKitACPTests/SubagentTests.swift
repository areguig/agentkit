import AgentKit
import Foundation
import Testing

@testable import AgentKitACP

@Suite(.timeLimit(.minutes(1)))
struct SubagentTests {
    private func session(_ agent: FakeAgent, reopening: String? = nil) -> AcpSession {
        var settings = AcpSession.Settings(
            directory: "/work", preamble: nil, ownTurnQuiet: .milliseconds(50), reopening: reopening)
        settings.subagents = true
        return AcpSession(channel: agent, settings: settings)
    }

    private func open(_ agent: FakeAgent) async -> AcpSession {
        let session = session(agent)
        await agent.handshake()
        return session
    }

    private static func text(_ text: String) -> String {
        #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\#(text)"}}"#
    }

    /// `state` is the raw JSON of that field; nil leaves it out.
    private static func subagent(_ id: String, _ state: String? = nil) -> String {
        #"{"sessionUpdate":"subagent_update","sessionId":"\#(id)"\#(state.map { #","state":\#($0)"# } ?? "")}"#
    }

    private static let running = #"{"state":"running"}"#
    private static let idle = #"{"state":"idle","stopReason":"end_turn"}"#
    private static let done = #"{"stopReason":"end_turn"}"#

    private func askPermission(_ agent: FakeAgent, id: String, in session: String) {
        askPermission(agent, rawID: "\"\(id)\"", in: session)
    }

    private func askPermission(_ agent: FakeAgent, rawID: String, in session: String) {
        agent.say(
            #"""
            {"jsonrpc":"2.0","id":\#(rawID),"method":"session/request_permission","params":{"sessionId":"\#(session)",
             "toolCall":{"toolCallId":"t1","title":"rm build","kind":"execute"},
             "options":[{"optionId":"yes","name":"Yes","kind":"allow_once"},{"optionId":"no","name":"No","kind":"reject_once"}]}}
            """#.replacingOccurrences(of: "\n", with: ""))
    }

    private func outcome(_ message: FakeAgent.Message) -> [String: String]? {
        message.result["outcome"] as? [String: String]
    }

    @Test func tellsTheAgentItUnderstandsSubagents() async {
        let agent = FakeAgent()
        let session = session(agent)
        let (initialize, _) = await agent.handshake()
        let capabilities = initialize.params["clientCapabilities"] as? [String: Any]
        #expect((capabilities?["subagents"] as? [String: Any])?.isEmpty == true)
        session.stop()
    }

    /// Not told of subagents, the agent asks for them in its own name: such an app hears of everything in a turn.
    @Test func anAppThatDoesNotAnswerSubagentsNeverHasOneWaiting() async throws {
        let agent = FakeAgent()
        let session = AcpSession(channel: agent, settings: .init(directory: "/work", preamble: nil, ownTurnQuiet: .seconds(1)))
        let (initialize, _) = await agent.handshake()
        let capabilities = try #require(initialize.params["clientCapabilities"] as? [String: Any])
        #expect(capabilities["subagents"] == nil)

        var reply = try session.ask("Clean up").makeAsyncIterator()
        _ = await agent.next()
        askPermission(agent, id: "sub", in: "s1")
        guard case .approval(let request) = try await reply.next() else {
            Issue.record("The approval isn't in the turn")
            return
        }
        try session.answer(request, decision: .allowOnce)
        #expect(outcome(await agent.next()) == ["outcome": "selected", "optionId": "yes"])
        session.stop()
    }

    @Test func whatSubagentsSayAndDoStaysOutOfTheReply() async throws {
        let agent = FakeAgent()
        let session = await open(agent)
        let reply = try session.ask("Check both")
        let prompt = await agent.next()
        agent.update(Self.text("On it"))
        agent.update(Self.subagent("a", Self.running))
        // Started by the first one: announced in its session.
        agent.update(Self.subagent("b", Self.running), in: "a")
        agent.update(Self.text("I'm a subagent"), in: "a")
        agent.update(#"{"sessionUpdate":"tool_call","toolCallId":"t1","title":"ls"}"#, in: "b")
        agent.update(#"{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"hmm"}}"#, in: "b")
        agent.update(Self.text(", both"))
        agent.answer(prompt, Self.done)
        #expect(try await collect(reply) == [.text("On it"), .text(", both")])
        session.stop()
    }

    @Test func whatSubagentsSayBetweenTurnsStartsNone() async throws {
        let agent = FakeAgent()
        let session = await open(agent)
        var own = session.ownTurns.makeAsyncIterator()
        agent.update(Self.subagent("a", Self.running))
        agent.update(Self.text("I'm a subagent"), in: "a")
        agent.update(Self.text("It found a bug"))
        let turn = try #require(await own.next())
        #expect(try await collect(turn) == [.text("It found a bug")])
        session.stop()
    }

    @Test func aSubagentsOptionsAreNotTheAgents() async {
        let agent = FakeAgent()
        let session = session(agent)
        var details = session.details.makeAsyncIterator()
        await agent.handshake()
        #expect(await details.next() == "Sonnet · low thinking")
        func options(_ model: String) -> String {
            let options = FakeAgent.options.replacingOccurrences(
                of: #""currentValue":"sonnet""#, with: #""currentValue":"\#(model)""#
            )
            .replacingOccurrences(of: #""currentValue":"low""#, with: #""currentValue":"high""#)
            return #"{"sessionUpdate":"config_option_update","configOptions":\#(options)}"#
        }
        agent.update(Self.subagent("a"))
        agent.update(options("opus"), in: "a")
        agent.update(options("sonnet"))
        #expect(await details.next() == "Sonnet · high thinking")
        session.stop()
    }

    @Test func tellsWhenTheFirstStartsAndTheLastIsDone() async throws {
        let agent = FakeAgent()
        let session = await open(agent)
        var atWork = session.subagentsAtWork.makeAsyncIterator()
        agent.update(Self.subagent("a", Self.running))
        agent.update(Self.subagent("b", Self.running))
        agent.update(Self.subagent("a", Self.idle))
        // Waiting for your OK is still at work, and a new title changes nothing.
        agent.update(Self.subagent("b", #"{"state":"requires_action"}"#))
        agent.update(Self.subagent("b"))
        agent.update(Self.subagent("b", Self.idle))
        agent.update(Self.subagent("a", Self.running))
        agent.close()
        // Off once with both done, on again for more work, and off with the agent gone.
        var seen: [Bool] = []
        while let next = await atWork.next() { seen.append(next) }
        #expect(seen == [true, false, true, false])
    }

    @Test(arguments: [#"{"state":"idle"}"#, #"{"state":"unknown"}"#, "null"])
    func isNoLongerAtWorkOnceNothingSaysSo(_ state: String) async {
        let agent = FakeAgent()
        let session = await open(agent)
        var atWork = session.subagentsAtWork.makeAsyncIterator()
        agent.update(Self.subagent("a", Self.running))
        #expect(await atWork.next() == true)
        agent.update(Self.subagent("a", state))
        #expect(await atWork.next() == false)
        session.stop()
    }

    @Test func aStateItDoesNotKnowDoesNotEndTheWork() async {
        let agent = FakeAgent()
        let session = await open(agent)
        agent.update(Self.subagent("a", Self.running))
        agent.update(Self.subagent("a", #"{"state":"paused"}"#))
        agent.update(Self.subagent("b", Self.running))
        agent.update(Self.subagent("b", Self.idle))
        agent.close()
        var seen: [Bool] = []
        for await next in session.subagentsAtWork { seen.append(next) }
        // Off only as the agent goes away: had "a" ended, "b" would have turned it on and off again.
        #expect(seen == [true, false])
    }

    @Test func aSubagentThatIsOnlyAnnouncedIsNotAtWork() async {
        let agent = FakeAgent()
        let session = await open(agent)
        agent.update(Self.subagent("a"))
        agent.close()
        for await _ in session.subagentsAtWork { Issue.record("Nothing was said to run") }
    }

    @Test func aSubagentsApprovalComesOutsideTheReplyAndSurvivesAnInterrupt() async throws {
        let agent = FakeAgent()
        let session = await open(agent)
        var approvals = session.subagentApprovals.makeAsyncIterator()
        let reply = try session.ask("Clean up")
        let prompt = await agent.next()
        agent.update(Self.subagent("a", Self.running))
        askPermission(agent, id: "sub", in: "a")
        let request = try #require(await approvals.next()?.first)
        #expect(request.summary == "rm build")
        #expect(request.spoken == "run a command")

        session.interrupt()
        #expect(try await collect(reply).isEmpty)
        #expect(await agent.next().method == "session/cancel")
        agent.answer(prompt, #"{"stopReason":"cancelled"}"#)

        try session.answer(request, decision: .allowOnce)
        let answer = await agent.next()
        #expect(answer.id as? String == "sub")
        #expect(outcome(answer) == ["outcome": "selected", "optionId": "yes"])
        // Nothing in between: the interruption left it open.
        #expect(await approvals.next() == [])
        session.stop()
    }

    @Test func aSubagentCanAskWhileTheAgentStops() async throws {
        let agent = FakeAgent()
        let session = await open(agent)
        var approvals = session.subagentApprovals.makeAsyncIterator()
        _ = try session.ask("Clean up")
        _ = await agent.next()
        agent.update(Self.subagent("a", Self.running))
        session.interrupt()
        #expect(await agent.next().method == "session/cancel")
        askPermission(agent, id: "main", in: "s1")
        #expect(outcome(await agent.next()) == ["outcome": "cancelled"])
        askPermission(agent, id: "sub", in: "a")
        let request = try #require(await approvals.next()?.first)
        try session.answer(request, decision: .deny)
        #expect(outcome(await agent.next()) == ["outcome": "selected", "optionId": "no"])
        session.stop()
    }

    @Test func onlyTheCancelledSubagentsApprovalIsWithdrawn() async throws {
        let agent = FakeAgent()
        let session = await open(agent)
        var approvals = session.subagentApprovals.makeAsyncIterator()
        for id in ["a", "b"] {
            agent.update(Self.subagent(id, Self.running))
            askPermission(agent, id: "ask-\(id)", in: id)
        }
        let first = try #require(await approvals.next()?.first)
        let both = try #require(await approvals.next())
        #expect(both.first == first && both.count == 2)
        // Done with one thing, it may still wait for your OK on another.
        agent.update(Self.subagent("b", Self.idle))
        agent.update(Self.subagent("a", #"{"state":"idle","stopReason":"cancelled"}"#))
        let withdrawn = await agent.next()
        #expect(withdrawn.id as? String == "ask-a")
        #expect(outcome(withdrawn) == ["outcome": "cancelled"])
        #expect(await approvals.next() == [both[1]])
        // Answered already: only the other one's answer goes out.
        try session.answer(first, decision: .allowOnce)
        try session.answer(both[1], decision: .allowOnce)
        #expect(await agent.next().id as? String == "ask-b")
        #expect(await approvals.next() == [])
        session.stop()
    }

    /// A number and a string that read the same are two requests in JSON-RPC. Answered last first, so taking the first
    /// match would show.
    @Test(arguments: [("1", #""1""#), (#""1""#, "1")])
    func eachAnswerGoesToItsOwnRequest(agents: String, subagents: String) async throws {
        let agent = FakeAgent()
        let session = await open(agent)
        var approvals = session.subagentApprovals.makeAsyncIterator()
        var reply = try session.ask("Clean up").makeAsyncIterator()
        _ = await agent.next()
        agent.update(Self.subagent("a", Self.running))
        askPermission(agent, rawID: agents, in: "s1")
        askPermission(agent, rawID: subagents, in: "a")
        guard case .approval(let main) = try await reply.next() else {
            Issue.record("The agent's approval isn't in its turn")
            return
        }
        let sub = try #require(await approvals.next()?.first)

        try session.answer(sub, decision: .deny)
        try session.answer(main, decision: .allowOnce)
        for (raw, option) in [(subagents, "no"), (agents, "yes")] {
            let answer = await agent.next()
            #expect(outcome(answer) == ["outcome": "selected", "optionId": option])
            #expect((answer.id is String) == raw.hasPrefix("\""))
        }
        #expect(await approvals.next() == [])
        session.stop()
    }

    @Test func nothingWaitsForYouOnceTheAgentIsGone() async {
        let agent = FakeAgent()
        let session = await open(agent)
        agent.update(Self.subagent("a", Self.running))
        askPermission(agent, id: "sub", in: "a")
        agent.close()
        var seen: [Int] = []
        for await waiting in session.subagentApprovals { seen.append(waiting.count) }
        #expect(seen == [1, 0])
    }

    /// The agent's own approvals stay in its turns.
    @Test func theAgentsOwnApprovalIsNotASubagents() async throws {
        let agent = FakeAgent()
        let session = await open(agent)
        let reply = try session.ask("Clean up")
        _ = await agent.next()
        agent.update(Self.subagent("a", Self.running))
        askPermission(agent, id: "main", in: "s1")
        agent.close()
        for await _ in session.subagentApprovals { Issue.record("No subagent asked") }
        var asked = 0
        do { for try await case .approval in reply { asked += 1 } } catch {}
        #expect(asked == 1)
    }

    @Test func aReplayedSubagentIsKnownButNotAtWork() async throws {
        let agent = FakeAgent()
        let session = session(agent, reopening: "s1")
        var own = session.ownTurns.makeAsyncIterator()
        agent.answer(await agent.next(), #"{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}"#)
        let load = await agent.next()
        agent.update(Self.subagent("a", Self.running))
        agent.update(Self.text("Old words"), in: "a")
        agent.answer(load, "{}")
        agent.update(Self.text("New words"), in: "a")
        agent.update(Self.text("Hello again"))
        let turn = try #require(await own.next())
        #expect(try await collect(turn) == [.text("Hello again")])
        agent.close()
        for await _ in session.subagentsAtWork { Issue.record("The replay doesn't say what runs now") }
    }
}
