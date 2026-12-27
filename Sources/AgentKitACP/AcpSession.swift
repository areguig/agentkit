import AgentKit
import Foundation
import Synchronization

/// A session with any agent that speaks the Agent Client Protocol.
///
/// Your turn is a `session/prompt` request: what the agent sends while it runs answers you. The agent gets one prompt
/// at a time: asked while it's still stopping the last one, it hears you once it has. What it sends with no prompt
/// running, such as the result of background work, is a turn of its own; ACP v1 marks no end for those, so one ends
/// after `ownTurnQuiet` without news, or at your next turn.
///
/// With `Settings.subagents`, those the agent exposes are sessions of their own: what they say and do stays out of its
/// turns. They go on when you interrupt; `subagentsAtWork` tells while they do, and `subagentApprovals` what they need
/// your OK for.
///
/// With `reopening` set, it picks up a session that already exists, such as one you went on with in the agent's
/// own CLI: through `session/resume` when the agent offers it, else `session/load`, whose replay of the history
/// is not delivered again.
public final class AcpSession: AgentSession {
    public struct Settings: Sendable {
        /// The folder the agent works in.
        public var directory: String
        /// Said once, before your first message: what the agent should know about your app.
        public var preamble: String?
        /// Said instead of `preamble` to an agent that can't use `mcpServers`, so it isn't told of tools it doesn't have.
        public var preambleWithoutServers: String?
        /// Offered to an agent that announces MCP over HTTP.
        public var mcpServers: [MCPServer]
        public var ownTurnQuiet: Duration
        /// How long your next message waits for the agent to confirm it stopped the last one; then it's sent anyway.
        public var stopLimit = Duration.seconds(10)
        /// Lets subagents go on when you interrupt. Only for an app that answers `subagentApprovals`: a subagent waits
        /// until it does.
        public var subagents = false
        /// Chosen as the session starts, by the name or id the agent gives it; unset keeps the agent's default.
        public var model: String?
        public var thinking: String?
        /// The agent's other choices, by option id, e.g. `["mode": "acceptEdits"]`.
        public var options: [String: String]
        /// The session to pick up instead of starting a new one.
        public var reopening: String?

        public init(
            directory: String, preamble: String?, mcpServers: [MCPServer] = [], ownTurnQuiet: Duration,
            model: String? = nil, thinking: String? = nil, options: [String: String] = [:],
            reopening: String? = nil
        ) {
            (self.directory, self.preamble, self.mcpServers, self.ownTurnQuiet) = (directory, preamble, mcpServers, ownTurnQuiet)
            (self.model, self.thinking, self.options, self.reopening) = (model, thinking, options, reopening)
        }
    }

    /// An MCP server the agent connects to for the session.
    public struct MCPServer: Sendable, Equatable {
        public var name: String
        public var url: URL
        public var headers: [String: String]

        public init(name: String, url: URL, headers: [String: String] = [:]) {
            (self.name, self.url, self.headers) = (name, url, headers)
        }
    }

    private struct State {
        var sessionID: String?
        var prompt: Prompt?
        /// The prompt the agent was sent and hasn't answered; not the one above while it's still stopping an earlier one.
        var unanswered: UUID?
        /// What you said that the agent wasn't sent yet, in order.
        var unsent: [String] = []
        var own: AgentTurn.Continuation?
        /// Bumped by every update to an own turn, so only the last one's quiet timer ends it.
        var ownNews = 0
        var options: [ACPWire.ConfigOption] = []
        /// Not answered yet, oldest first.
        var approvals: [PendingApproval] = []
        /// The subagents the agent announced, by session id, and whether each is at work.
        var subagents: [String: Bool] = [:]
        var preambleSent = false
        /// Stopped by you: what fails from here on is the session ending, not a problem to report.
        var stopped = false

        /// Working on a prompt nobody listens to any more: what it still sends is dropped.
        var isStopping: Bool { unanswered != nil && prompt?.id != unanswered }

        /// Forgets the approvals one session waits on, to answer them as cancelled.
        mutating func takeApprovals(of subagent: String?) -> [JSONRPCID] {
            defer { approvals.removeAll { $0.subagent == subagent } }
            return approvals.filter { $0.subagent == subagent }.map(\.id)
        }

        var subagentApprovals: [ApprovalRequest] { approvals.filter { $0.subagent != nil }.map(\.request) }
    }

    private struct PendingApproval {
        let request: ApprovalRequest
        let id: JSONRPCID
        let options: [ACPWire.PermissionOption]
        /// The subagent that asks, by session id; nil for the agent itself.
        let subagent: String?
    }

    /// Your turn, until it's answered or interrupted.
    private struct Prompt {
        let id: UUID
        let reply: AgentTurn.Continuation
    }

    private let peer: JSONRPCPeer
    private let channel: LineChannel
    private let settings: Settings
    private let state = Mutex(State())
    /// Held from deciding to send or cancel a prompt until it's written, so a cancel never overtakes its prompt.
    /// Recursive: a write that fails at once goes on to the next message from inside it.
    private let sending = NSRecursiveLock()
    private let setup: Task<Opened, Error>

    /// Set while `session/load` replays the history: already delivered, so dropped.
    private let replaying: Flag

    private final class Flag: Sendable {
        let on = Atomic(false)
    }

    private struct Opened: Sendable {
        let sessionID: String
        let configOptions: [ACPWire.ConfigOption]
        let canUseServers: Bool
    }
    public let ownTurns: AsyncStream<AgentTurn>
    private let ownTurnsContinuation: AsyncStream<AgentTurn>.Continuation
    public let details: AsyncStream<String>
    private let detailsContinuation: AsyncStream<String>.Continuation
    public let models: AsyncStream<[String]>
    private let modelsContinuation: AsyncStream<[String]>.Continuation
    public let options: AsyncStream<[AgentOption]>
    private let optionsContinuation: AsyncStream<[AgentOption]>.Continuation
    public let subagentsAtWork: AsyncStream<Bool>
    private let subagentsAtWorkContinuation: AsyncStream<Bool>.Continuation
    public let subagentApprovals: AsyncStream<[ApprovalRequest]>
    private let subagentApprovalsContinuation: AsyncStream<[ApprovalRequest]>.Continuation
    public let problems: AsyncStream<String>
    private let problemsContinuation: AsyncStream<String>.Continuation

    public init(channel: LineChannel, settings: Settings) {
        self.channel = channel
        self.settings = settings
        let peer = JSONRPCPeer(channel: channel)
        self.peer = peer
        (ownTurns, ownTurnsContinuation) = AsyncStream<AgentTurn>.makeStream()
        (details, detailsContinuation) = AsyncStream<String>.makeStream()
        (models, modelsContinuation) = AsyncStream<[String]>.makeStream()
        (options, optionsContinuation) = AsyncStream<[AgentOption]>.makeStream()
        (subagentsAtWork, subagentsAtWorkContinuation) = AsyncStream<Bool>.makeStream()
        (subagentApprovals, subagentApprovalsContinuation) = AsyncStream<[ApprovalRequest]>.makeStream()
        (problems, problemsContinuation) = AsyncStream<String>.makeStream()
        let replaying = Flag()
        self.replaying = replaying
        setup = Task {
            let initialized = try await peer.request(
                "initialize",
                ACPWire.InitializeParams(
                    clientCapabilities: .init(subagents: settings.subagents ? .init() : nil),
                    clientInfo: .init(name: AgentLog.appName, version: "1")),
                as: ACPWire.InitializeResult.self)
            let capabilities = initialized.agentCapabilities
            let canUseServers = capabilities?.mcpCapabilities?.http == true
            let servers = (canUseServers ? settings.mcpServers : []).map { server in
                ACPWire.MCPServer(
                    name: server.name, url: server.url.absoluteString,
                    headers: server.headers.sorted { $0.key < $1.key }.map { .init(name: $0.key, value: $0.value) })
            }
            guard let id = settings.reopening else {
                let session = try await peer.request(
                    "session/new", ACPWire.NewSessionParams(cwd: settings.directory, mcpServers: servers),
                    as: ACPWire.NewSessionResult.self)
                guard let id = session.sessionId else {
                    throw AgentFailure(message: "The agent started a session without an id.")
                }
                return Opened(sessionID: id, configOptions: session.configOptions, canUseServers: canUseServers)
            }
            let reopen = ACPWire.ReopenSessionParams(sessionId: id, cwd: settings.directory, mcpServers: servers)
            if capabilities?.canResume == true {
                let session = try await peer.request("session/resume", reopen, as: ACPWire.NewSessionResult.self)
                return Opened(sessionID: id, configOptions: session.configOptions, canUseServers: canUseServers)
            }
            guard capabilities?.loadSession == true else {
                throw AgentFailure(message: "The agent can't pick up a session again.")
            }
            replaying.on.store(true, ordering: .sequentiallyConsistent)
            let answer = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                // Ended in reading order: the replay is everything before the answer, nothing after it.
                peer.request("session/load", reopen) { answer in
                    replaying.on.store(false, ordering: .sequentiallyConsistent)
                    continuation.resume(with: answer)
                }
            }
            let session = try JSONDecoder().decode(ACPWire.NewSessionResult.self, from: answer)
            return Opened(sessionID: id, configOptions: session.configOptions, canUseServers: canUseServers)
        }
        Task { [self] in
            do {
                let session = try await setup.value
                state.withLock { $0.sessionID = session.sessionID }
                show(session.configOptions)
                let chosen =
                    [(Self.isCategory("model"), settings.model), (Self.isCategory("thought_level"), settings.thinking)]
                    + settings.options.sorted { $0.key < $1.key }.map { id, value in ({ $0.id == id }, value) }
                for case (let option, let wanted?) in chosen {
                    do {
                        try await apply(choice(option, wanted: wanted))
                    } catch is ChangeLater {
                        // The agent offers no such choice: nothing to apply.
                    } catch {
                        problemsContinuation.yield("Couldn't choose \(wanted): \(error.localizedDescription)")
                    }
                }
            } catch is AgentStopped {
                // Reported as the agent goes away, before its streams end.
            } catch {
                problemsContinuation.yield("Couldn't start the session: \(error.localizedDescription)")
            }
        }
        peer.start(handle: { [self] in receive($0) }, closed: { [self] in closeTurns() })
    }

    /// The agent's id for this conversation, once it's open: its CLI picks it up from there.
    public var resumableID: String? {
        get async { try? await setup.value.sessionID }
    }

    /// Whether the agent can use the MCP servers it was offered, once the session is open.
    public var canUseServers: Bool {
        get async { (try? await setup.value.canUseServers) ?? false }
    }

    // MARK: Turns

    /// Asking over a reply still running interrupts it. Messages the agent wasn't sent yet go with this one.
    public func ask(_ text: String) throws -> AgentTurn {
        let (reply, continuation) = AgentTurn.makeStream()
        let id = UUID()
        if state.withLock({ $0.prompt != nil }) { endReply() }
        state.withLock { state in
            // Your turn ends the agent's own: what comes next answers you.
            state.own?.finish()
            state.own = nil
            state.unsent.append(text)
            state.prompt = Prompt(id: id, reply: continuation)
        }
        Task { [self] in
            do {
                let session = try await setup.value
                sendPrompt(session)
                guard let stopping = state.withLock({ $0.isStopping ? $0.unanswered : nil }) else { return }
                try await Task.sleep(for: settings.stopLimit)
                answered(stopping)
                sendPrompt(session)
            } catch {
                finishPrompt(id) { $0.finish(throwing: error) }
            }
        }
        return reply
    }

    /// Sends what you said, unless the agent still has a prompt to answer: its answer sends it then.
    private func sendPrompt(_ session: Opened) {
        sending.lock()
        defer { sending.unlock() }
        let prompt = state.withLock { state -> (id: UUID, blocks: [ACPWire.TextBlock])? in
            guard let prompt = state.prompt, state.unanswered == nil, !state.unsent.isEmpty else { return nil }
            let preamble = state.preambleSent ? nil : preamble(for: session)
            let blocks = ([preamble].compactMap { $0 } + state.unsent).map { ACPWire.TextBlock(text: $0) }
            state.preambleSent = true
            state.unsent = []
            state.unanswered = prompt.id
            // Known from the moment there's a prompt to cancel.
            state.sessionID = session.sessionID
            return (prompt.id, blocks)
        }
        guard let prompt else { return }
        // Ended in reading order, so what the agent sends right after its answer is a turn of its own.
        peer.request("session/prompt", ACPWire.PromptParams(sessionId: session.sessionID, prompt: prompt.blocks)) {
            [self] answer in
            answered(prompt.id)
            finishPrompt(prompt.id) { reply in Self.end(reply, with: answer) }
            sendPrompt(session)
        }
    }

    private func preamble(for session: Opened) -> String? {
        session.canUseServers ? settings.preamble : settings.preambleWithoutServers ?? settings.preamble
    }

    private func answered(_ id: UUID) {
        state.withLock { if $0.unanswered == id { $0.unanswered = nil } }
    }

    private static func end(_ reply: AgentTurn.Continuation, with answer: Result<Data, Error>) {
        do {
            let result = try JSONDecoder().decode(ACPWire.PromptResult.self, from: answer.get())
            if let usage = result.usage {
                reply.yield(
                    .activity(
                        .usage(
                            inputTokens: (usage.inputTokens ?? 0) + (usage.cachedReadTokens ?? 0)
                                + (usage.cachedWriteTokens ?? 0),
                            outputTokens: usage.outputTokens ?? 0, cost: nil)))
            }
            guard result.stopReason != "refusal" else { throw AgentFailure(message: "The agent refused to continue.") }
            reply.finish()
        } catch {
            reply.finish(throwing: error)
        }
    }

    private func finishPrompt(_ id: UUID, _ finish: (AgentTurn.Continuation) -> Void) {
        let reply = state.withLock { state -> AgentTurn.Continuation? in
            guard state.prompt?.id == id else { return nil }
            defer { state.prompt = nil }
            return state.prompt?.reply
        }
        reply.map(finish)
    }

    /// Stops the reply in progress: the prompt is cancelled and its approvals answered as cancelled, and a message the
    /// agent wasn't sent yet never is. Subagents go on, and so do their approvals. An own turn can't be stopped in ACP v1, so it's only no longer delivered.
    public func interrupt() {
        sending.lock()
        defer { sending.unlock() }
        state.withLock { $0.unsent = [] }
        endReply()
    }

    private func endReply() {
        sending.lock()
        defer { sending.unlock() }
        let (sessionID, approvals) = state.withLock { state -> (String?, [JSONRPCID]) in
            state.own?.finish()
            state.own = nil
            // Only a prompt the agent was sent, and only once.
            let sessionID = state.prompt.flatMap { $0.id == state.unanswered ? state.sessionID : nil }
            state.prompt?.reply.finish()
            state.prompt = nil
            return (sessionID, state.takeApprovals(of: nil))
        }
        for id in approvals { try? peer.respond(to: id, with: ACPWire.PermissionResult.cancelled) }
        if let sessionID { try? peer.notify("session/cancel", ACPWire.SessionParams(sessionId: sessionID)) }
    }

    public func stop() {
        state.withLock { $0.stopped = true }
        channel.close()
    }

    private func closeTurns() {
        let diedStarting = state.withLock { $0.sessionID == nil && !$0.stopped }
        if diedStarting { problemsContinuation.yield("Couldn't start the session: the agent stopped. Its log may say why.") }
        state.withLock { state in
            state.prompt?.reply.finish(throwing: AgentStopped())
            state.prompt = nil
            state.own?.finish()
            state.own = nil
            // Gone with the agent, as far as anyone can tell.
            if state.subagents.values.contains(true) { subagentsAtWorkContinuation.yield(false) }
            state.subagents = [:]
            if !state.subagentApprovals.isEmpty { subagentApprovalsContinuation.yield([]) }
            state.approvals = []
        }
        ownTurnsContinuation.finish()
        subagentsAtWorkContinuation.finish()
        subagentApprovalsContinuation.finish()
        detailsContinuation.finish()
        modelsContinuation.finish()
        optionsContinuation.finish()
        problemsContinuation.finish()
    }

    // MARK: What the agent sends

    private func receive(_ message: JSONRPCPeer.Incoming) {
        switch message {
        case .notification("session/update", let params):
            guard let notification = try? JSONDecoder().decode(ACPWire.SessionNotification.self, from: params) else { return }
            let isReplay = replaying.on.load(ordering: .sequentiallyConsistent)
            if case .subagent(let id, let work) = notification.update {
                // Replayed, it tells whose session that is, not what runs now.
                return update(subagent: id, work: isReplay ? nil : work)
            }
            guard !isReplay, !isSubagent(notification.sessionId) else { return }
            switch notification.update {
            case .agentText(let text): deliver(.text(text))
            case .agentThought(let text): deliver(.activity(.thinking(text)))
            case .toolCall(let id, let title, let input):
                deliver(.activity(.toolStarted(id: id, name: title, input: Activity.trimmed(input, limit: 200))))
            case .toolCallUpdate(let id, let status, let output):
                guard status == "completed" || status == "failed" else { return }
                deliver(.activity(.toolFinished(id: id, output: Activity.trimmed(output), failed: status == "failed")))
            case .configOptions(let options):
                show(options)
            case .subagent, .other:
                break
            }
        case .request(let id, "session/request_permission", let params):
            guard let request = try? JSONDecoder().decode(ACPWire.PermissionRequest.self, from: params) else {
                try? peer.respond(to: id, with: JSONRPCError(code: -32602, message: "Invalid params"))
                return
            }
            let summary = request.toolCall.title ?? "use a tool"
            // Its own id: the agent's may be the number 1 for one request and the string "1" for another.
            let approval = ApprovalRequest(
                id: UUID().uuidString, tool: summary, summary: summary, spoken: request.toolCall.spokenAction,
                canAlwaysAllow: request.options.contains { $0.kind == "allow_always" })
            let subagent = isSubagent(request.sessionId) ? request.sessionId : nil
            let isStopping = state.withLock { state in
                // Only the agent itself stops; its subagents go on.
                let isStopping = state.isStopping && subagent == nil
                if !isStopping {
                    state.approvals.append(
                        PendingApproval(request: approval, id: id, options: request.options, subagent: subagent))
                }
                if subagent != nil { subagentApprovalsContinuation.yield(state.subagentApprovals) }
                return isStopping
            }
            // Left unanswered, it would keep the agent from ever stopping.
            if isStopping {
                try? peer.respond(to: id, with: ACPWire.PermissionResult.cancelled)
            } else if subagent == nil {
                deliver(.approval(approval))
            }
        case .request(let id, let method, _):
            try? peer.respond(to: id, with: JSONRPCError.methodNotFound(method))
        case .notification:
            break
        }
    }

    /// Announced before anything else about it, at any depth.
    private func isSubagent(_ sessionID: String) -> Bool {
        state.withLock { $0.subagents[sessionID] != nil }
    }

    private func update(subagent id: String, work: ACPWire.SubagentWork?) {
        let withdrawn = state.withLock { state -> [JSONRPCID] in
            let before = state.subagents.values.contains(true)
            state.subagents[id] = work.map { $0 == .running } ?? state.subagents[id] ?? false
            let after = state.subagents.values.contains(true)
            if after != before { subagentsAtWorkContinuation.yield(after) }
            let withdrawn = work == .cancelled ? state.takeApprovals(of: id) : []
            if !withdrawn.isEmpty { subagentApprovalsContinuation.yield(state.subagentApprovals) }
            return withdrawn
        }
        for id in withdrawn { try? peer.respond(to: id, with: ACPWire.PermissionResult.cancelled) }
    }

    /// To the prompt running; with none, to the agent's own turn, started if needed.
    private func deliver(_ reply: AgentReply) {
        let ownNews = state.withLock { state -> Int? in
            guard !state.isStopping else { return nil }
            if let prompt = state.prompt {
                prompt.reply.yield(reply)
                return nil
            }
            if state.own == nil {
                let (turn, continuation) = AgentTurn.makeStream()
                state.own = continuation
                ownTurnsContinuation.yield(turn)
            }
            state.own?.yield(reply)
            state.ownNews += 1
            return state.ownNews
        }
        guard let ownNews else { return }
        Task { [self] in
            try? await Task.sleep(for: settings.ownTurnQuiet)
            state.withLock { state in
                guard state.ownNews == ownNews else { return }
                state.own?.finish()
                state.own = nil
            }
        }
    }

    public func answer(_ request: ApprovalRequest, decision: ApprovalDecision) throws {
        let pending = state.withLock { state -> PendingApproval? in
            guard let index = state.approvals.firstIndex(where: { $0.request.id == request.id }) else { return nil }
            let pending = state.approvals.remove(at: index)
            if pending.subagent != nil { subagentApprovalsContinuation.yield(state.subagentApprovals) }
            return pending
        }
        guard let pending else { return }
        let preferred: [String] =
            switch decision {
            case .allowOnce: ["allow_once", "allow_always"]
            case .allowAlways: ["allow_always", "allow_once"]
            case .deny: ["reject_once", "reject_always"]
            }
        guard let option = preferred.lazy.compactMap({ kind in pending.options.first { $0.kind == kind } }).first else {
            return try peer.respond(to: pending.id, with: ACPWire.PermissionResult.cancelled)
        }
        try peer.respond(to: pending.id, with: ACPWire.PermissionResult.selected(option.optionId))
    }

    // MARK: Model and thinking

    public var thinkingLevels: [String] {
        state.withLock { $0.options.first { $0.category == "thought_level" }?.values.map(\.name) ?? [] }
    }

    public func setModel(_ model: String) throws {
        try change(Self.isCategory("model"), to: model)
    }

    public func setThinking(_ level: String) throws {
        try change(Self.isCategory("thought_level"), to: level)
    }

    private typealias Which = @Sendable (ACPWire.ConfigOption) -> Bool

    private static func isCategory(_ category: String) -> Which {
        { $0.category == category }
    }

    /// Checks the choice now; the agent confirms it in the background, and a refusal is reported as a problem.
    private func change(_ option: Which, to wanted: String) throws {
        let change = try choice(option, wanted: wanted)
        Task { [self] in
            do {
                try await apply(change)
            } catch {
                problemsContinuation.yield(
                    "Couldn't change the \(change.option.name.lowercased()): \(error.localizedDescription)")
            }
        }
    }

    private struct Choice {
        let sessionID: String
        let option: ACPWire.ConfigOption
        let value: ACPWire.ConfigOption.Value
    }

    /// Picks the value by its id or name, exactly, else the first that contains it ("opus" → "Claude Opus 5.5").
    private func choice(_ which: Which, wanted: String) throws -> Choice {
        let (sessionID, option) = state.withLock { ($0.sessionID, $0.options.first(where: which)) }
        guard let sessionID, let option else { throw ChangeLater() }
        let matches = { (value: ACPWire.ConfigOption.Value) in
            value.value.caseInsensitiveCompare(wanted) == .orderedSame
                || value.name.caseInsensitiveCompare(wanted) == .orderedSame
        }
        guard
            let value = option.values.first(where: matches)
                ?? option.values.first(where: {
                    $0.name.localizedCaseInsensitiveContains(wanted) || $0.value.localizedCaseInsensitiveContains(wanted)
                })
        else { throw AgentFailure(message: "The agent has no \(option.name.lowercased()) called \(wanted).") }
        return Choice(sessionID: sessionID, option: option, value: value)
    }

    private func apply(_ choice: Choice) async throws {
        let result = try await peer.request(
            "session/set_config_option",
            ACPWire.SetConfigOptionParams(
                sessionId: choice.sessionID, configId: choice.option.id,
                value: choice.value.value),
            as: ACPWire.ConfigOptionsResult.self)
        show(result.configOptions)
    }

    /// Keeps the agent's options and tells which model and thinking level it runs.
    private func show(_ options: [ACPWire.ConfigOption]) {
        state.withLock { $0.options = options }
        let current = { (category: String) in
            options.first { $0.category == category }.flatMap { option in
                option.values.first { $0.value == option.currentValue }?.name
            }
        }
        if let model = options.first(where: { $0.category == "model" }) { modelsContinuation.yield(model.values.map(\.name)) }
        optionsContinuation.yield(
            options.filter { $0.category != "model" && $0.category != "thought_level" }.map { option in
                AgentOption(id: option.id, name: option.name, values: option.values.map { .init(id: $0.value, name: $0.name) })
            })
        if let details = agentDetails(model: current("model"), thinking: current("thought_level")) {
            detailsContinuation.yield(details)
        }
    }
}
