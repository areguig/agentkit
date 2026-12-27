import AgentKit
import Foundation
import Testing

@testable import AgentKitACP

@Suite(.timeLimit(.minutes(1)))
struct AcpSessionTests {
    private func session(
        _ agent: FakeAgent, preamble: String? = "You are heard by voice.",
        quiet: Duration = .milliseconds(50), stopLimit: Duration = .seconds(300)
    ) -> AcpSession {
        var settings = AcpSession.Settings(directory: "/work", preamble: preamble, ownTurnQuiet: quiet)
        settings.stopLimit = stopLimit
        return AcpSession(channel: agent, settings: settings)
    }

    @Test func startsWithInitializeThenANewSessionInTheFolder() async {
        let agent = FakeAgent()
        let session = session(agent)
        let (initialize, newSession) = await agent.handshake()
        #expect(initialize.method == "initialize")
        #expect(initialize.params["protocolVersion"] as? Int == 1)
        #expect(newSession.method == "session/new")
        #expect(newSession.params["cwd"] as? String == "/work")
        session.stop()
    }

    @Test func tellsTheModelAndThinkingLevelAndListsTheModels() async {
        let agent = FakeAgent()
        let session = session(agent)
        var details = session.details.makeAsyncIterator()
        var models = session.models.makeAsyncIterator()
        await agent.handshake()
        #expect(await models.next() == ["Sonnet", "Claude Opus"])
        #expect(await details.next() == "Sonnet · low thinking")
        #expect(session.thinkingLevels == ["low", "high"])
        session.stop()
    }

    @Test func yourTurnIsThePromptAndSaysThePreambleOnlyFirst() async throws {
        let agent = FakeAgent()
        let session = session(agent)
        await agent.handshake()

        let first = try session.ask("Hi")
        let prompt = await agent.next()
        #expect(prompt.method == "session/prompt")
        #expect(
            (prompt.params["prompt"] as? [[String: Any]])?.compactMap { $0["text"] as? String } == [
                "You are heard by voice.", "Hi",
            ])
        agent.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Hello"}}"#)
        agent.update(#"{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"hmm"}}"#)
        agent.answer(prompt, #"{"stopReason":"end_turn","usage":{"inputTokens":3,"outputTokens":2,"cachedReadTokens":5}}"#)
        #expect(
            try await collect(first) == [
                .text("Hello"), .activity(.thinking("hmm")),
                .activity(.usage(inputTokens: 8, outputTokens: 2, cost: nil)),
            ])

        let second = try session.ask("Again")
        let next = await agent.next()
        #expect((next.params["prompt"] as? [[String: Any]])?.compactMap { $0["text"] as? String } == ["Again"])
        agent.answer(next, #"{"stopReason":"end_turn"}"#)
        #expect(try await collect(second).isEmpty)
        session.stop()
    }

    @Test func whatTheAgentSaysWithNoPromptIsATurnOfItsOwnThatEndsWhenQuiet() async throws {
        let agent = FakeAgent()
        let session = session(agent)
        await agent.handshake()
        var own = session.ownTurns.makeAsyncIterator()
        agent.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"The build passed."}}"#)
        let turn = try #require(await own.next())
        #expect(try await collect(turn) == [.text("The build passed.")])
        session.stop()
    }

    @Test func speakingEndsTheAgentsOwnTurn() async throws {
        let agent = FakeAgent()
        let session = session(agent, quiet: .seconds(300))
        await agent.handshake()
        var own = session.ownTurns.makeAsyncIterator()
        agent.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Done."}}"#)
        let turn = try #require(await own.next())
        let reply = try session.ask("Thanks")
        #expect(try await collect(turn) == [.text("Done.")])
        let prompt = await agent.next()
        agent.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Welcome."}}"#)
        agent.answer(prompt, #"{"stopReason":"end_turn"}"#)
        #expect(try await collect(reply) == [.text("Welcome.")])
        session.stop()
    }

    @Test func toolCallsBecomeActivity() async throws {
        let agent = FakeAgent()
        let session = session(agent)
        await agent.handshake()
        let reply = try session.ask("Run it")
        let prompt = await agent.next()
        agent.update(
            #"{"sessionUpdate":"tool_call","toolCallId":"t1","title":"$ make","status":"pending","rawInput":{"command":"make"}}"#)
        agent.update(#"{"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"in_progress"}"#)
        agent.update(
            #"{"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"completed","content":[{"type":"content","content":{"type":"text","text":"ok"}}]}"#
        )
        agent.answer(prompt, #"{"stopReason":"end_turn"}"#)
        #expect(
            try await collect(reply) == [
                .activity(.toolStarted(id: "t1", name: "$ make", input: #"{"command":"make"}"#)),
                .activity(.toolFinished(id: "t1", output: "ok", failed: false)),
            ])
        session.stop()
    }

    @Test func anApprovalIsAnsweredWithTheOptionOfTheChosenKind() async throws {
        let agent = FakeAgent()
        let session = session(agent)
        await agent.handshake()
        var replies = try session.ask("Delete it").makeAsyncIterator()
        _ = await agent.next()
        agent.say(
            #"""
            {"jsonrpc":"2.0","id":"perm-1","method":"session/request_permission","params":{"sessionId":"s1",
             "toolCall":{"toolCallId":"t1","title":"rm build"},
             "options":[{"optionId":"a","name":"Allow","kind":"allow_once"},{"optionId":"b","name":"Always","kind":"allow_always"},
                        {"optionId":"c","name":"Reject","kind":"reject_once"}]}}
            """#)
        guard case .approval(let request) = try await replies.next() else {
            Issue.record("no approval")
            return
        }
        #expect(request.summary == "rm build")
        #expect(request.spoken == "use a tool")
        #expect(request.canAlwaysAllow)
        try session.answer(request, decision: .allowAlways)
        let answer = await agent.next()
        #expect(answer.id as? String == "perm-1")
        #expect(answer.result["outcome"] as? [String: String] == ["outcome": "selected", "optionId": "b"])
        session.stop()
    }

    @Test func anApprovalIsSpokenByItsKindNotItsCommand() async throws {
        let agent = FakeAgent()
        let session = session(agent)
        await agent.handshake()
        var replies = try session.ask("Clean up").makeAsyncIterator()
        _ = await agent.next()
        agent.say(
            #"""
            {"jsonrpc":"2.0","id":"perm-2","method":"session/request_permission","params":{"sessionId":"s1",
             "toolCall":{"toolCallId":"t2","title":"`cd /work && rm -rf build`","kind":"execute"},
             "options":[{"optionId":"a","name":"Allow","kind":"allow_once"}]}}
            """#)
        guard case .approval(let request) = try await replies.next() else {
            Issue.record("no approval")
            return
        }
        #expect(request.summary == "`cd /work && rm -rf build`")
        #expect(request.spoken == "run a command")
        session.stop()
    }

    @Test func anInterruptCancelsThePromptAndDropsWhatFollowsIt() async throws {
        let agent = FakeAgent()
        let session = session(agent)
        await agent.handshake()
        var own = session.ownTurns.makeAsyncIterator()
        let reply = try session.ask("Long task")
        let prompt = await agent.next()
        agent.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Working"}}"#)
        var replies = reply.makeAsyncIterator()
        #expect(try await replies.next() == .text("Working"))
        session.interrupt()
        #expect(try await replies.next() == nil)
        let cancel = await agent.next()
        #expect(cancel.method == "session/cancel")
        agent.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":" still"}}"#)
        agent.answer(prompt, #"{"stopReason":"cancelled"}"#)
        // The late text belonged to the cancelled prompt: it starts no turn of the agent's own.
        agent.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Later news"}}"#)
        let turn = try #require(await own.next())
        #expect(try await collect(turn) == [.text("Later news")])
        session.stop()
    }

    @Test func switchesTheModelByNameThroughItsConfigOption() async throws {
        let agent = FakeAgent()
        let session = session(agent)
        var details = session.details.makeAsyncIterator()
        await agent.handshake()
        _ = await details.next()
        try session.setModel("opus")
        let request = await agent.next()
        #expect(request.method == "session/set_config_option")
        #expect(request.params["configId"] as? String == "model")
        #expect(request.params["value"] as? String == "opus")
        agent.answer(
            request,
            #"{"configOptions":\#(FakeAgent.options.replacingOccurrences(of: #""currentValue":"sonnet""#, with: #""currentValue":"opus""#))}"#
        )
        #expect(await details.next() == "Claude Opus · low thinking")
        #expect(throws: AgentFailure.self) { try session.setModel("gemini") }
        session.stop()
    }

    @Test func choosesTheConfiguredModelAndThinkingAsTheCallStarts() async {
        let agent = FakeAgent()
        let session = AcpSession(
            channel: agent,
            settings: .init(
                directory: "/work", preamble: nil, ownTurnQuiet: .seconds(1),
                model: "opus", thinking: "high"))
        await agent.handshake()
        let first = await agent.next()
        agent.answer(first, #"{"configOptions":\#(FakeAgent.options)}"#)
        let second = await agent.next()
        #expect([first, second].map { $0.params["configId"] as? String } == ["model", "effort"])
        #expect([first, second].map { $0.params["value"] as? String } == ["opus", "high"])
        session.stop()
    }

    @Test func listsTheAgentsOtherChoicesAndMakesTheConfiguredOnesAsTheCallStarts() async {
        let agent = FakeAgent()
        let session = AcpSession(
            channel: agent,
            settings: .init(
                directory: "/work", preamble: nil, ownTurnQuiet: .seconds(1),
                options: ["mode": "plan"]))
        var options = session.options.makeAsyncIterator()
        let initialize = await agent.next()
        agent.answer(initialize, #"{"protocolVersion":1}"#)
        let newSession = await agent.next()
        agent.answer(
            newSession,
            #"{"sessionId":"s1","configOptions":[{"id":"mode","name":"Mode","category":"mode","type":"select","currentValue":"default","options":[{"value":"default","name":"Ask first"},{"value":"plan","name":"Plan only"}]},{"id":"model","name":"Model","category":"model","type":"select","currentValue":"m","options":[{"value":"m","name":"M"}]}]}"#
        )
        #expect(
            await options.next() == [
                AgentOption(
                    id: "mode", name: "Mode",
                    values: [.init(id: "default", name: "Ask first"), .init(id: "plan", name: "Plan only")])
            ])
        let change = await agent.next()
        #expect(change.params["configId"] as? String == "mode")
        #expect(change.params["value"] as? String == "plan")
        session.stop()
    }

    @Test func theAgentGoingAwayFailsTheTurnAsStopped() async throws {
        let agent = FakeAgent()
        let session = session(agent)
        await agent.handshake()
        let reply = try session.ask("Hi")
        _ = await agent.next()
        agent.close()
        await #expect(throws: AgentStopped.self) { _ = try await collect(reply) }
    }

    @Test func hangingUpWhileTheAgentStartsIsNotAProblem() async {
        let agent = FakeAgent()
        let session = session(agent)
        _ = await agent.next()
        session.stop()
        agent.close()
        var problems = session.problems.makeAsyncIterator()
        #expect(await problems.next() == nil)
    }

    @Test func anAgentThatDiesWhileStartingIsAProblem() async {
        let agent = FakeAgent()
        let session = session(agent)
        _ = await agent.next()
        var problems = session.problems.makeAsyncIterator()
        agent.close()
        #expect(await problems.next()?.hasPrefix("Couldn't start the session") == true)
        session.stop()
    }

    // MARK: Picking a session up again

    private func reopening(_ agent: FakeAgent, _ id: String) -> AcpSession {
        AcpSession(
            channel: agent,
            settings: .init(
                directory: "/work", preamble: "You are heard by voice.",
                ownTurnQuiet: .milliseconds(50), reopening: id))
    }

    private func initialized(_ agent: FakeAgent, capabilities: String) async {
        let initialize = await agent.next()
        agent.answer(initialize, #"{"protocolVersion":1,"agentCapabilities":\#(capabilities)}"#)
    }

    @Test func aNewSessionTellsItsIDForItsCLI() async {
        let agent = FakeAgent()
        let session = session(agent)
        await agent.handshake()
        #expect(await session.resumableID == "s1")
        session.stop()
    }

    @Test func reopensASessionThroughResumeWhenTheAgentOffersIt() async throws {
        let agent = FakeAgent()
        let session = reopening(agent, "kept")
        await initialized(agent, capabilities: #"{"loadSession":true,"sessionCapabilities":{"resume":{}}}"#)
        let resume = await agent.next()
        #expect(resume.method == "session/resume")
        #expect(resume.params["sessionId"] as? String == "kept")
        #expect(resume.params["cwd"] as? String == "/work")
        agent.answer(resume, #"{"configOptions":\#(FakeAgent.options)}"#)
        #expect(await session.resumableID == "kept")

        let reply = try session.ask("Back")
        let prompt = await agent.next()
        #expect(prompt.params["sessionId"] as? String == "kept")
        // Back from the keyboard, the voice rules are said again.
        #expect(
            (prompt.params["prompt"] as? [[String: Any]])?.compactMap { $0["text"] as? String } == [
                "You are heard by voice.", "Back",
            ])
        agent.answer(prompt, #"{"stopReason":"end_turn"}"#)
        _ = try await collect(reply)
        session.stop()
    }

    @Test func reopensThroughLoadWithoutHearingTheReplayedHistory() async throws {
        let agent = FakeAgent()
        let session = reopening(agent, "kept")
        var ownTurns = session.ownTurns.makeAsyncIterator()
        await initialized(agent, capabilities: #"{"loadSession":true}"#)
        let load = await agent.next()
        #expect(load.method == "session/load")
        #expect(load.params["sessionId"] as? String == "kept")
        agent.update(#"{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"Earlier"}}"#)
        agent.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Said before"}}"#)
        agent.answer(load, "{}")
        #expect(await session.resumableID == "kept")

        agent.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"News"}}"#)
        let own = try #require(await ownTurns.next())
        #expect(try await collect(own) == [.text("News")])
        session.stop()
    }

    @Test func anAgentThatCannotReopenIsAProblem() async {
        let agent = FakeAgent()
        let session = reopening(agent, "kept")
        var problems = session.problems.makeAsyncIterator()
        await initialized(agent, capabilities: "{}")
        #expect(await problems.next() == "Couldn't start the session: The agent can't pick up a session again.")
        session.stop()
    }

    @Test func answersRequestsItDoesNotSupportWithAnError() async {
        let agent = FakeAgent()
        let session = session(agent)
        await agent.handshake()
        agent.say(#"{"jsonrpc":"2.0","id":9,"method":"fs/read_text_file","params":{"path":"/etc/hosts"}}"#)
        let answer = await agent.next()
        #expect((answer.object["error"] as? [String: Any])?["code"] as? Int == -32601)
        session.stop()
    }

    // MARK: Turns that overlap

    /// Asks, and lets the agent start on it.
    private func busy(_ agent: FakeAgent, _ session: AcpSession) async throws -> (turn: AgentTurn, prompt: FakeAgent.Message) {
        await agent.handshake()
        let turn = try session.ask("Long task")
        return (turn, await agent.next())
    }

    private static func text(_ text: String) -> String {
        #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\#(text)"}}"#
    }

    private static let permission =
        #"{"jsonrpc":"2.0","id":"p","method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"t","title":"rm"},"options":[{"optionId":"a","name":"","kind":"allow_once"}]}}"#
    private static let cancelled = #"{"stopReason":"cancelled"}"#
    private static let done = #"{"stopReason":"end_turn"}"#

    @Test func askingAgainInterruptsTheReplyAndWaitsForTheAgentToStop() async throws {
        let agent = FakeAgent()
        let session = session(agent, preamble: nil)
        let (first, long) = try await busy(agent, session)
        let second = try session.ask("Something else")
        #expect(try await collect(first).isEmpty)
        #expect(await agent.next().method == "session/cancel")

        // A request here would come before the prompt, had it been sent already.
        agent.update(Self.text("Late"))
        agent.say(#"{"jsonrpc":"2.0","id":"probe","method":"fs/read_text_file","params":{}}"#)
        #expect(await agent.next().id as? String == "probe")

        agent.answer(long, Self.cancelled)
        let prompt = await agent.next()
        #expect(prompt.texts == ["Something else"])
        agent.update(Self.text("Sure"))
        agent.answer(prompt, Self.done)
        #expect(try await collect(second) == [.text("Sure")])
        session.stop()
    }

    @Test func messagesThatWaitForTheAgentToStopGoTogetherInOrder() async throws {
        let agent = FakeAgent()
        let session = session(agent, preamble: nil)
        let (_, long) = try await busy(agent, session)
        let second = try session.ask("Use Postgres")
        let third = try session.ask("And keep the tests")
        let fourth = try session.ask("Go")
        #expect(try await collect(second).isEmpty)
        #expect(try await collect(third).isEmpty)
        // One cancel for the one prompt it has.
        #expect(await agent.next().method == "session/cancel")
        agent.answer(long, Self.cancelled)
        let prompt = await agent.next()
        #expect(prompt.texts == ["Use Postgres", "And keep the tests", "Go"])
        agent.update(Self.text("On it"))
        agent.answer(prompt, Self.done)
        #expect(try await collect(fourth) == [.text("On it")])

        _ = try session.ask("Thanks")
        #expect(await agent.next().texts == ["Thanks"])
        session.stop()
    }

    @Test func aMessageInterruptedWhileItWaitsIsNeverSent() async throws {
        let agent = FakeAgent()
        let session = session(agent, preamble: nil)
        let (_, long) = try await busy(agent, session)
        let dropped = try session.ask("Delete the folder")
        #expect(await agent.next().method == "session/cancel")
        session.interrupt()
        #expect(try await collect(dropped).isEmpty)
        agent.answer(long, Self.cancelled)
        _ = try session.ask("Hello")
        #expect(await agent.next().texts == ["Hello"])
        session.stop()
    }

    /// A cancel that overtook its prompt would leave a message you stopped running.
    @Test func anInterruptAsThePromptIsWrittenIsSentAfterIt() async throws {
        let agent = FakeAgent()
        let session = session(agent, preamble: nil)
        await agent.handshake()
        agent.onSend = { line in
            guard String(decoding: line, as: UTF8.self).contains(#"session\/prompt"#) else { return }
            let interrupted = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                session.interrupt()
                interrupted.signal()
            }
            // Time to overtake, if it can; when it has to wait for this write, that's the point.
            _ = interrupted.wait(timeout: .now() + 0.3)
        }
        let turn = try session.ask("Delete the folder")
        #expect(await agent.next().method == "session/prompt")
        #expect(await agent.next().method == "session/cancel")
        #expect(try await collect(turn).isEmpty)
        session.stop()
    }

    @Test func anAgentThatNeverConfirmsItStoppedStillHearsYou() async throws {
        let agent = FakeAgent()
        let session = session(agent, preamble: nil, stopLimit: .milliseconds(50))
        let (_, long) = try await busy(agent, session)
        let second = try session.ask("Still there?")
        #expect(await agent.next().method == "session/cancel")
        let prompt = await agent.next()
        #expect(prompt.texts == ["Still there?"])
        // Its answer to the first one, late, doesn't end the second.
        agent.answer(long, Self.cancelled)
        agent.update(Self.text("Yes"))
        agent.answer(prompt, Self.done)
        #expect(try await collect(second) == [.text("Yes")])
        session.stop()
    }

    /// The agent waits for the answer before it stops, and you wait for the agent.
    @Test func anApprovalAskedWhileStoppingIsCancelledAndNotShown() async throws {
        let agent = FakeAgent()
        let session = session(agent, preamble: nil)
        let (_, long) = try await busy(agent, session)
        let second = try session.ask("Something else")
        #expect(await agent.next().method == "session/cancel")
        agent.say(Self.permission)
        let answer = await agent.next()
        #expect(answer.id as? String == "p")
        #expect(answer.result["outcome"] as? [String: String] == ["outcome": "cancelled"])
        agent.answer(long, Self.cancelled)
        agent.answer(await agent.next(), Self.done)
        #expect(try await collect(second).isEmpty)
        session.stop()
    }

    @Test func anInterruptCancelsTheApprovalOfTheAgentsOwnTurn() async throws {
        let agent = FakeAgent()
        let session = session(agent, quiet: .seconds(300))
        await agent.handshake()
        var own = session.ownTurns.makeAsyncIterator()
        agent.say(Self.permission)
        _ = try #require(await own.next())
        session.interrupt()
        let answer = await agent.next()
        #expect(answer.id as? String == "p")
        #expect(answer.result["outcome"] as? [String: String] == ["outcome": "cancelled"])
        session.stop()
    }

    @Test func theAgentGoingAwayFailsTheMessageThatWaits() async throws {
        let agent = FakeAgent()
        let session = session(agent)
        _ = try await busy(agent, session)
        let waiting = try session.ask("Something else")
        agent.close()
        await #expect(throws: AgentStopped.self) { _ = try await collect(waiting) }
        session.stop()
    }

    @Test func aTurnInterruptedBeforeTheSessionOpensIsNeverSent() async throws {
        let agent = FakeAgent()
        let session = session(agent)
        let dropped = try session.ask("Never mind")
        session.interrupt()
        #expect(try await collect(dropped).isEmpty)
        let kept = try session.ask("Hello")
        await agent.handshake()
        let prompt = await agent.next()
        // The preamble goes with the first turn the agent really gets.
        #expect(prompt.texts == ["You are heard by voice.", "Hello"])
        agent.answer(prompt, #"{"stopReason":"end_turn"}"#)
        #expect(try await collect(kept).isEmpty)
        session.stop()
    }

    @Test func aRefusalFailsTheTurn() async throws {
        let agent = FakeAgent()
        let session = session(agent)
        await agent.handshake()
        let reply = try session.ask("Hi")
        agent.answer(await agent.next(), #"{"stopReason":"refusal"}"#)
        let failure = await #expect(throws: AgentFailure.self) { _ = try await collect(reply) }
        #expect(failure?.message == "The agent refused to continue.")
        session.stop()
    }

    @Test func usageCountsCachedTokensAsInput() async throws {
        let agent = FakeAgent()
        let session = session(agent)
        await agent.handshake()
        let reply = try session.ask("Hi")
        agent.answer(
            await agent.next(),
            #"{"stopReason":"end_turn","usage":{"inputTokens":1,"cachedReadTokens":10,"cachedWriteTokens":100,"outputTokens":7}}"#
        )
        #expect(try await collect(reply) == [.activity(.usage(inputTokens: 111, outputTokens: 7, cost: nil))])
        session.stop()
    }

    // MARK: Approvals

    private func approval(_ agent: FakeAgent, _ session: AcpSession, options: String) async throws -> ApprovalRequest {
        await agent.handshake()
        var replies = try session.ask("Go").makeAsyncIterator()
        _ = await agent.next()
        agent.say(
            #"{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"t"},"options":\#(options)}}"#
        )
        guard case .approval(let request) = try await replies.next() else { throw AgentFailure(message: "no approval") }
        return request
    }

    @Test(arguments: [
        (ApprovalDecision.allowOnce, "once"), (.allowAlways, "always"), (.deny, "no"),
    ])
    func aDecisionPicksItsOwnKindOfOption(_ decision: ApprovalDecision, _ picked: String) async throws {
        let agent = FakeAgent()
        let session = session(agent)
        let request = try await approval(
            agent, session,
            options: #"""
                [{"optionId":"never","name":"","kind":"reject_always"},{"optionId":"no","name":"","kind":"reject_once"},
                 {"optionId":"always","name":"","kind":"allow_always"},{"optionId":"once","name":"","kind":"allow_once"}]
                """#)
        #expect(request.summary == "use a tool")
        try session.answer(request, decision: decision)
        let answer = await agent.next()
        #expect(answer.id as? Int == 7)
        #expect(answer.result["outcome"] as? [String: String] == ["outcome": "selected", "optionId": picked])
        session.stop()
    }

    @Test func aDecisionTheAgentHasNoOptionForCancels() async throws {
        let agent = FakeAgent()
        let session = session(agent)
        let request = try await approval(agent, session, options: #"[{"optionId":"a","name":"","kind":"allow_once"}]"#)
        #expect(!request.canAlwaysAllow)
        try session.answer(request, decision: .deny)
        #expect(await agent.next().result["outcome"] as? [String: String] == ["outcome": "cancelled"])
        session.stop()
    }

    @Test func anInterruptAnswersThePendingApprovalOnlyOnce() async throws {
        let agent = FakeAgent()
        let session = session(agent)
        let request = try await approval(agent, session, options: #"[{"optionId":"a","name":"","kind":"allow_once"}]"#)
        session.interrupt()
        #expect(await agent.next().result["outcome"] as? [String: String] == ["outcome": "cancelled"])
        #expect(await agent.next().method == "session/cancel")
        try session.answer(request, decision: .allowOnce)
        // Nothing for the late answer: the next message answers the agent's next request.
        agent.say(#"{"jsonrpc":"2.0","id":"probe","method":"fs/read_text_file","params":{}}"#)
        #expect(await agent.next().id as? String == "probe")
        session.stop()
    }

    @Test func anApprovalItCannotReadIsAnsweredWithAnError() async {
        let agent = FakeAgent()
        let session = session(agent)
        await agent.handshake()
        agent.say(#"{"jsonrpc":"2.0","id":"p","method":"session/request_permission","params":{}}"#)
        let answer = await agent.next()
        #expect(answer.id as? String == "p")
        #expect((answer.object["error"] as? [String: Any])?["code"] as? Int == -32602)
        session.stop()
    }

    // MARK: Choices

    @Test func changesTheThinkingLevelByPartOfItsName() async throws {
        let agent = FakeAgent()
        let session = session(agent)
        await agent.handshake()
        var details = session.details.makeAsyncIterator()
        _ = await details.next()
        try session.setThinking("HIG")
        let request = await agent.next()
        #expect(request.params["configId"] as? String == "effort")
        #expect(request.params["value"] as? String == "high")
        session.stop()
    }

    @Test func aChangeTheAgentRefusesIsAProblem() async throws {
        let agent = FakeAgent()
        let session = session(agent)
        await agent.handshake()
        var details = session.details.makeAsyncIterator()
        _ = await details.next()
        var problems = session.problems.makeAsyncIterator()
        try session.setModel("opus")
        agent.refuse(await agent.next(), "Not on this plan")
        #expect(await problems.next() == "Couldn't change the model: Not on this plan")
        session.stop()
    }

    @Test func aChoiceTheAgentDoesNotHaveIsAProblemAsTheSessionStarts() async {
        let agent = FakeAgent()
        let session = AcpSession(
            channel: agent,
            settings: .init(directory: "/work", preamble: nil, ownTurnQuiet: .seconds(1), model: "gemini", options: ["none": "x"])
        )
        var problems = session.problems.makeAsyncIterator()
        await agent.handshake()
        #expect(await problems.next() == "Couldn't choose gemini: The agent has no model called gemini.")
        session.stop()
        agent.close()
        // An option the agent doesn't offer at all is nothing to report.
        #expect(await problems.next() == nil)
    }

    @Test func aChangeBeforeTheSessionOpensIsForLater() {
        let session = session(FakeAgent())
        #expect(throws: ChangeLater.self) { try session.setModel("opus") }
        #expect(session.thinkingLevels.isEmpty)
        session.stop()
    }

    @Test func followsTheOptionsTheAgentChangesItself() async {
        let agent = FakeAgent()
        let session = session(agent)
        await agent.handshake()
        var details = session.details.makeAsyncIterator()
        #expect(await details.next() == "Sonnet · low thinking")
        agent.update(
            #"{"sessionUpdate":"config_option_update","configOptions":[{"id":"model","name":"Model","category":"model","type":"select","currentValue":"m","options":[{"value":"m","name":"M"}]}]}"#
        )
        #expect(await details.next() == "M")
        session.stop()
    }

    /// Exactly by id or name first, so "Opus" isn't taken for the "Opus Plan" listed before it; else by part of either.
    @Test(arguments: [("Opus", "o-1"), ("O-1", "o-1"), ("son", "s-1"), ("s-", "s-1")])
    func findsAValueByItsNameOrID(_ wanted: String, _ picked: String) async {
        let agent = FakeAgent()
        let session = AcpSession(
            channel: agent, settings: .init(directory: "/work", preamble: nil, ownTurnQuiet: .seconds(1), model: wanted))
        await initialized(agent, capabilities: "{}")
        agent.answer(
            await agent.next(),
            #"""
            {"sessionId":"s1","configOptions":[{"id":"model","name":"Model","category":"model","type":"select","currentValue":"x",
             "options":[{"value":"o-10","name":"Opus Plan"},{"value":"o-1","name":"Opus"},{"value":"s-1","name":"Sonnet"}]}]}
            """#)
        #expect(await agent.next().params["value"] as? String == picked)
        session.stop()
    }

    @Test func makesTheConfiguredChoicesInOrderOfTheirID() async {
        let agent = FakeAgent()
        let ids = ["a", "b", "c", "d", "e"]
        let session = AcpSession(
            channel: agent,
            settings: .init(
                directory: "/work", preamble: nil, ownTurnQuiet: .seconds(1),
                options: Dictionary(uniqueKeysWithValues: ids.map { ($0, "on") })))
        let options = ids.reversed().map {
            #"{"id":"\#($0)","name":"\#($0)","type":"select","currentValue":"off","options":[{"value":"on","name":"On"}]}"#
        }.joined(separator: ",")
        await initialized(agent, capabilities: "{}")
        agent.answer(await agent.next(), #"{"sessionId":"s1","configOptions":[\#(options)]}"#)
        for id in ids {
            let change = await agent.next()
            #expect(change.params["configId"] as? String == id)
            agent.answer(change, #"{"configOptions":[\#(options)]}"#)
        }
        session.stop()
    }

    // MARK: Starting and stopping

    @Test func givesTheAgentItsMCPServersWithTheirHeadersInOrder() async {
        let agent = FakeAgent()
        let server = AcpSession.MCPServer(
            name: "app", url: URL(string: "http://127.0.0.1:1/mcp")!,
            headers: ["X-Run": "1", "Authorization": "Bearer t", "M": "2"])
        let session = AcpSession(
            channel: agent, settings: .init(directory: "/work", preamble: nil, mcpServers: [server], ownTurnQuiet: .seconds(1)))
        let (_, newSession) = await agent.handshake(capabilities: Self.http)
        let sent = (newSession.params["mcpServers"] as? [[String: Any]])?.first
        #expect(sent?["type"] as? String == "http")
        #expect(sent?["name"] as? String == "app")
        #expect(sent?["url"] as? String == "http://127.0.0.1:1/mcp")
        #expect(
            sent?["headers"] as? [[String: String]] == [
                ["name": "Authorization", "value": "Bearer t"], ["name": "M", "value": "2"], ["name": "X-Run", "value": "1"],
            ])
        session.stop()
    }

    private static let http = #"{"mcpCapabilities":{"http":true}}"#

    private func sessionWithServer(_ agent: FakeAgent, without: String?, reopening: String? = nil) -> AcpSession {
        var settings = AcpSession.Settings(
            directory: "/work", preamble: "Use the tool.",
            mcpServers: [.init(name: "app", url: URL(string: "http://127.0.0.1:1/mcp")!)],
            ownTurnQuiet: .seconds(1), reopening: reopening)
        settings.preambleWithoutServers = without
        return AcpSession(channel: agent, settings: settings)
    }

    @Test func anAgentWithMCPOverHTTPIsToldOfTheTools() async throws {
        let agent = FakeAgent()
        let session = sessionWithServer(agent, without: "No tool.")
        await agent.handshake(capabilities: Self.http)
        #expect(await session.canUseServers)
        _ = try session.ask("Hi")
        #expect(await agent.next().texts == ["Use the tool.", "Hi"])
        session.stop()
    }

    @Test(arguments: ["{}", #"{"mcpCapabilities":{}}"#, #"{"mcpCapabilities":{"http":false,"sse":true}}"#])
    func anAgentWithoutMCPOverHTTPGetsNoServersAndIsNotToldOfThem(capabilities: String) async throws {
        let agent = FakeAgent()
        let session = sessionWithServer(agent, without: "No tool.")
        let (_, newSession) = await agent.handshake(capabilities: capabilities)
        #expect((newSession.params["mcpServers"] as? [Any])?.isEmpty == true)
        #expect(await !session.canUseServers)
        _ = try session.ask("Hi")
        #expect(await agent.next().texts == ["No tool.", "Hi"])
        session.stop()
    }

    @Test func withoutAnotherPreambleTheUsualOneIsSaid() async throws {
        let agent = FakeAgent()
        let session = sessionWithServer(agent, without: nil)
        await agent.handshake()
        _ = try session.ask("Hi")
        #expect(await agent.next().texts == ["Use the tool.", "Hi"])
        session.stop()
    }

    @Test(arguments: [#""sessionCapabilities":{"resume":{}}"#, #""loadSession":true"#], [true, false])
    func aReopenedSessionGetsTheServersOnlyOverHTTP(reopens: String, http: Bool) async {
        let agent = FakeAgent()
        let session = sessionWithServer(agent, without: nil, reopening: "s1")
        agent.answer(
            await agent.next(), #"{"protocolVersion":1,"agentCapabilities":{\#(reopens),"mcpCapabilities":{"http":\#(http)}}}"#)
        let reopen = await agent.next()
        #expect((reopen.params["mcpServers"] as? [Any])?.count == (http ? 1 : 0))
        agent.answer(reopen, "{}")
        #expect(await session.canUseServers == http)
        session.stop()
    }

    @Test func aSessionThatNeverOpensCannotUseServers() async {
        let agent = FakeAgent()
        let session = sessionWithServer(agent, without: nil)
        agent.close()
        #expect(await !session.canUseServers)
    }

    @Test func aSessionWithoutAnIDIsAProblem() async {
        let agent = FakeAgent()
        let session = session(agent)
        var problems = session.problems.makeAsyncIterator()
        await initialized(agent, capabilities: "{}")
        agent.answer(await agent.next(), "{}")
        #expect(await problems.next() == "Couldn't start the session: The agent started a session without an id.")
        #expect(await session.resumableID == nil)
        session.stop()
    }

    @Test func anAgentThatFailsToStartFailsTheTurnWaitingForIt() async throws {
        let agent = FakeAgent()
        let session = session(agent)
        let reply = try session.ask("Hi")
        agent.refuse(await agent.next(), "Sign in first")
        let error = await #expect(throws: JSONRPCError.self) { _ = try await collect(reply) }
        #expect(error?.localizedDescription == "Sign in first")
        session.stop()
    }

    @Test func stoppingClosesTheChannelAndEndsEveryStream() async {
        let agent = FakeAgent()
        let session = session(agent)
        await agent.handshake()
        #expect(await session.resumableID == "s1")
        session.stop()
        for await problem in session.problems { Issue.record("unexpected problem: \(problem)") }
        for await _ in session.ownTurns { Issue.record("unexpected turn") }
        for await _ in session.details {}
        for await _ in session.models {}
        for await _ in session.options {}
        for await _ in session.subagentsAtWork { Issue.record("no subagent was at work") }
        for await _ in session.subagentApprovals { Issue.record("unexpected approval") }
    }

    @Test func theAgentGoingAwayEndsItsOwnTurn() async throws {
        let agent = FakeAgent()
        let session = session(agent, quiet: .seconds(300))
        await agent.handshake()
        var own = session.ownTurns.makeAsyncIterator()
        agent.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Done."}}"#)
        let turn = try #require(await own.next())
        agent.close()
        #expect(try await collect(turn) == [.text("Done.")])
    }

    @Test func anInterruptEndsTheAgentsOwnTurn() async throws {
        let agent = FakeAgent()
        let session = session(agent, quiet: .seconds(300))
        await agent.handshake()
        var own = session.ownTurns.makeAsyncIterator()
        agent.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Done."}}"#)
        let turn = try #require(await own.next())
        session.interrupt()
        #expect(try await collect(turn) == [.text("Done.")])
        session.stop()
    }

    /// Each piece of news gives the turn its full quiet time again.
    @Test func anOwnTurnGoesOnWhileNewsKeepComing() async throws {
        let agent = FakeAgent()
        let session = session(agent, quiet: .milliseconds(600))
        await agent.handshake()
        var own = session.ownTurns.makeAsyncIterator()
        for word in ["a", "b", "c"] {
            agent.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\#(word)"}}"#)
            try await Task.sleep(for: .milliseconds(350))
        }
        let turn = try #require(await own.next())
        #expect(try await collect(turn) == [.text("a"), .text("b"), .text("c")])
        session.stop()
    }

    @Test func onlyAFinishedToolCallIsReportedAndSaysIfItFailed() async throws {
        let agent = FakeAgent()
        let session = session(agent)
        await agent.handshake()
        let reply = try session.ask("Run it")
        let prompt = await agent.next()
        agent.update(#"{"sessionUpdate":"tool_call","toolCallId":"t"}"#)
        agent.update(#"{"sessionUpdate":"tool_call_update","toolCallId":"t"}"#)
        agent.update(#"{"sessionUpdate":"tool_call_update","toolCallId":"t","status":"failed"}"#)
        agent.answer(prompt, #"{"stopReason":"end_turn"}"#)
        #expect(
            try await collect(reply) == [
                .activity(.toolStarted(id: "t", name: "tool", input: "")),
                .activity(.toolFinished(id: "t", output: "", failed: true)),
            ])
        session.stop()
    }
}
