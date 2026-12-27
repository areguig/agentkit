import Foundation

/// One turn of the agent's reply, as it comes; it ends with the turn.
public typealias AgentTurn = AsyncThrowingStream<AgentReply, Error>

/// A live conversation with one agent.
public protocol AgentSession: Sendable {
    /// Sends one user turn and returns its reply. A reply still running is interrupted first.
    func ask(_ text: String) throws -> AgentTurn
    /// Answers an approval the current turn or a subagent is waiting on.
    func answer(_ request: ApprovalRequest, decision: ApprovalDecision) throws
    /// Stops the reply in progress; the current `ask` stream ends.
    func interrupt()
    /// Ends the conversation.
    func stop()
    /// The agent's own id for the conversation, which its CLI can pick up; nil for agents without one.
    var resumableID: String? { get async }
    /// What runs the agent, e.g. "gpt-6-luna · low thinking", as soon as the agent tells.
    var details: AsyncStream<String> { get }
    /// Turns the agent takes without being asked, such as telling what its background work found.
    var ownTurns: AsyncStream<AgentTurn> { get }
    /// Whether subagents are at work, each time it changes: they go on after the turn that started them, so don't end
    /// the conversation on them.
    var subagentsAtWork: AsyncStream<Bool> { get }
    /// What subagents wait for your OK on now, oldest first, each time it changes. No turn carries these and none ends
    /// them: a request stays until `answer`, or until its subagent no longer needs it.
    var subagentApprovals: AsyncStream<[ApprovalRequest]> { get }
    /// Something that went wrong between turns, such as background work that can't be checked on.
    var problems: AsyncStream<String> { get }
    /// Models the agent offers, each time it lists them, for the switcher.
    var models: AsyncStream<[String]> { get }
    /// The other choices the agent offers, such as how it asks for approval, each time it lists them.
    var options: AsyncStream<[AgentOption]> { get }
    /// Thinking levels, from least to most.
    var thinkingLevels: [String] { get }
    /// Switches the model for the rest of the session.
    func setModel(_ model: String) throws
    /// Changes how much the agent thinks for the rest of the session; throws `ChangeLater` when it only applies
    /// from the next session.
    func setThinking(_ level: String) throws
}

/// An agent reported that its turn failed.
public struct AgentFailure: LocalizedError {
    public let message: String

    public init(message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// A choice the agent offers besides its model and thinking level, in its own words: Claude's "Mode",
/// Copilot's "Allow all"…
public struct AgentOption: Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let values: [Value]

    public struct Value: Equatable, Hashable, Sendable {
        public let id: String
        public let name: String

        public init(id: String, name: String) {
            (self.id, self.name) = (id, name)
        }
    }

    public init(id: String, name: String, values: [Value]) {
        (self.id, self.name, self.values) = (id, name, values)
    }
}

/// The agent can't make this change mid-session; it applies from the next session.
public struct ChangeLater: Error {
    public init() {}
}

extension AgentSession {
    public func answer(_ request: ApprovalRequest, decision: ApprovalDecision) throws {}
    public var resumableID: String? { get async { nil } }
    public var details: AsyncStream<String> { AsyncStream { $0.finish() } }
    public var ownTurns: AsyncStream<AgentTurn> { AsyncStream { $0.finish() } }
    public var subagentsAtWork: AsyncStream<Bool> { AsyncStream { $0.finish() } }
    public var subagentApprovals: AsyncStream<[ApprovalRequest]> { AsyncStream { $0.finish() } }
    public var problems: AsyncStream<String> { AsyncStream { $0.finish() } }
    public var models: AsyncStream<[String]> { AsyncStream { $0.finish() } }
    public var options: AsyncStream<[AgentOption]> { AsyncStream { $0.finish() } }
    public var thinkingLevels: [String] { [] }
    public func setModel(_ model: String) throws { throw ChangeLater() }
    public func setThinking(_ level: String) throws { throw ChangeLater() }
}

/// "gpt-6-luna" and "low" → "gpt-6-luna · low thinking"; a level that already says thinking is kept as it is.
public func agentDetails(model: String?, thinking: String?) -> String? {
    let level = thinking.flatMap { level -> String? in
        guard level != "off", !level.isEmpty else { return nil }
        return level.localizedCaseInsensitiveContains("thinking") ? level : "\(level) thinking"
    }
    let parts = [model, level].compactMap { $0 }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
}

/// A piece of an agent's turn.
public enum AgentReply: Equatable, Sendable {
    case text(String)
    /// The agent is paused until `answer` is called.
    case approval(ApprovalRequest)
    /// What the agent does besides talking: thinking, tools, usage.
    case activity(Activity)
}

/// Everything in an agent's stream that isn't its reply's text.
public enum Activity: Equatable, Sendable {
    /// A piece of the agent's visible reasoning.
    case thinking(String)
    /// A tool call starting; `input` is a short readable form of its arguments (a command, a path…).
    case toolStarted(id: String, name: String, input: String)
    /// A tool call's result, trimmed to a readable length.
    case toolFinished(id: String, output: String, failed: Bool)
    /// A background helper (subagent, delegation) starting or reporting back.
    case helper(String)
    /// Tokens and cost of the turn, when the agent reports them.
    case usage(inputTokens: Int, outputTokens: Int, cost: Double?)
}

extension Activity {
    /// Results can be huge; only the start is kept, with how much was left out.
    public static func trimmed(_ text: String, limit: Int = 4_000) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "\n… \(text.count - limit) more characters"
    }
}

/// Your answer to an `ApprovalRequest`.
public enum ApprovalDecision: Equatable, Sendable {
    case allowOnce, allowAlways, deny
}

/// Something the agent wants to do that needs a yes or no from you.
public struct ApprovalRequest: Equatable, Identifiable, Sendable {
    public let id: String
    public let tool: String
    /// What the agent says the action does, shown in full: often the exact command.
    public let summary: String
    /// A few words to say out loud or fit in a notification, such as "run a command": a command read aloud is noise.
    public let spoken: String
    /// Whether "always" is a choice: the agent can remember the answer.
    public let canAlwaysAllow: Bool

    public init(id: String, tool: String, summary: String, spoken: String? = nil, canAlwaysAllow: Bool = false) {
        self.id = id
        self.tool = tool
        self.summary = summary
        self.spoken = spoken ?? summary
        self.canAlwaysAllow = canAlwaysAllow
    }
}
