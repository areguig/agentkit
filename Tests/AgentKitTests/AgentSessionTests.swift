import AgentKit
import Testing

/// Only what the protocol asks for; everything else is optional for an agent.
private struct MinimalSession: AgentSession {
    func ask(_ text: String) throws -> AgentTurn { AgentTurn { $0.finish() } }
    func interrupt() {}
    func stop() {}
}

@Suite(.timeLimit(.minutes(1)))
struct AgentSessionTests {
    @Test func whatAnAgentDoesNotOfferIsEmptyAndEnds() async {
        let session = MinimalSession()
        #expect(await session.resumableID == nil)
        #expect(session.thinkingLevels.isEmpty)
        for await _ in session.details { Issue.record("no details expected") }
        for await _ in session.ownTurns { Issue.record("no turn expected") }
        for await _ in session.problems { Issue.record("no problem expected") }
        for await _ in session.models { Issue.record("no models expected") }
        for await _ in session.options { Issue.record("no options expected") }
    }

    @Test func anAgentThatCannotSwitchSaysTheChangeIsForLater() {
        #expect(throws: ChangeLater.self) { try MinimalSession().setModel("opus") }
        #expect(throws: ChangeLater.self) { try MinimalSession().setThinking("high") }
    }

    @Test func aFailureReadsAsTheAgentsOwnMessage() {
        #expect(AgentFailure(message: "Out of credits").localizedDescription == "Out of credits")
    }

    @Test func anApprovalIsSpokenAsItsSummaryUnlessToldOtherwise() {
        #expect(ApprovalRequest(id: "1", tool: "sh", summary: "rm build").spoken == "rm build")
        #expect(ApprovalRequest(id: "1", tool: "sh", summary: "rm build", spoken: "run a command").spoken == "run a command")
        #expect(!ApprovalRequest(id: "1", tool: "sh", summary: "rm build").canAlwaysAllow)
    }

    @Test func aLongResultKeepsItsStartAndTellsWhatIsLeftOut() {
        #expect(Activity.trimmed("12345", limit: 5) == "12345")
        #expect(Activity.trimmed("1234567", limit: 5) == "12345\n… 2 more characters")
    }
}
