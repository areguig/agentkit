import AgentKit
import Foundation
import Testing

@testable import AgentKitACP

@Suite(.timeLimit(.minutes(1)))
struct JSONRPCPeerTests {
    private struct Params: Encodable { let value = 1 }
    private struct Echo: Decodable, Equatable { let echoed: Int }

    private func started(_ agent: FakeAgent, closed: @escaping @Sendable () -> Void = {}) -> JSONRPCPeer {
        let peer = JSONRPCPeer(channel: agent)
        peer.start(handle: { _ in }, closed: closed)
        return peer
    }

    @Test func matchesEachAnswerToItsRequest() async throws {
        let agent = FakeAgent()
        let peer = started(agent)
        let first = Task { try await peer.request("first", Params(), as: Echo.self) }
        let firstRequest = await agent.next()
        let second = Task { try await peer.request("second", Params(), as: Echo.self) }
        let secondRequest = await agent.next()
        // Answered in the other order.
        agent.answer(secondRequest, #"{"echoed":2}"#)
        agent.answer(firstRequest, #"{"echoed":1}"#)
        #expect(try await first.value == Echo(echoed: 1))
        #expect(try await second.value == Echo(echoed: 2))
    }

    @Test func anErrorAnswerThrowsIt() async throws {
        let agent = FakeAgent()
        let peer = started(agent)
        let result = Task { try await peer.request("nope", Params(), as: Echo.self) }
        let request = await agent.next()
        agent.say(#"{"jsonrpc":"2.0","id":\#(request.id!),"error":{"code":-32601,"message":"Method not found"}}"#)
        await #expect(throws: JSONRPCError(code: -32601, message: "Method not found")) { _ = try await result.value }
    }

    @Test func requestsWaitingWhenThePeerGoesAwayFailAsStopped() async throws {
        let agent = FakeAgent()
        let (closed, closing) = AsyncStream<Void>.makeStream()
        let peer = started(agent) { closing.finish() }
        let result = Task { try await peer.request("slow", Params(), as: Echo.self) }
        _ = await agent.next()
        agent.close()
        await #expect(throws: AgentStopped.self) { _ = try await result.value }
        for await _ in closed {}
        await #expect(throws: AgentStopped.self) { _ = try await peer.request("late", Params(), as: Echo.self) }
    }

    /// A channel to an agent that is already gone.
    private struct GoneChannel: LineChannel {
        let lines = AsyncThrowingStream<Data, Error> { _ in }
        func send(_ line: Data) throws { throw AgentStopped() }
        func close() {}
    }

    @Test func aRequestThatCannotBeSentFails() async {
        let peer = JSONRPCPeer(channel: GoneChannel())
        await #expect(throws: AgentStopped.self) { _ = try await peer.request("any", Params(), as: Echo.self) }
        #expect(throws: AgentStopped.self) { try peer.notify("any", Params()) }
    }

    @Test func handsOverRequestsAndNotificationsInOrderAndSkipsWhatIsNotAMessage() async {
        let agent = FakeAgent()
        let (received, continuation) = AsyncStream<String>.makeStream()
        let peer = JSONRPCPeer(channel: agent)
        peer.start(
            handle: { message in
                switch message {
                case .request(let id, let method, let params):
                    continuation.yield("request \(id) \(method) \(String(decoding: params, as: UTF8.self))")
                case .notification(let method, let params):
                    continuation.yield("notification \(method) \(String(decoding: params, as: UTF8.self))")
                }
            }, closed: { continuation.finish() })
        agent.say("Welcome to the agent!")
        agent.say("[1]")
        agent.say(#"{"jsonrpc":"2.0","id":99,"result":{}}"#)
        agent.say(#"{"jsonrpc":"2.0","id":4,"method":"a","params":{"x":1}}"#)
        agent.say(#"{"jsonrpc":"2.0","id":"four","method":"b"}"#)
        agent.say(#"{"jsonrpc":"2.0","method":"c","params":null}"#)
        agent.close()
        #expect(
            await received.reduce(into: []) { $0.append($1) } == [
                #"request 4 a {"x":1}"#, "request four b {}", "notification c {}",
            ])
    }

    @Test func messagesCarryTheVersionAndOnlyRequestsAnID() async throws {
        let agent = FakeAgent()
        let peer = started(agent)
        try peer.notify("note", Params())
        let notification = await agent.next()
        #expect(notification.object["jsonrpc"] as? String == "2.0")
        #expect(notification.params["value"] as? Int == 1)
        #expect(notification.id == nil)
        for wanted in [1, 2] {
            peer.request("ask", Params()) { _ in }
            #expect(await agent.next().id as? Int == wanted)
        }
        try peer.respond(to: .string("a"), with: JSONRPCError.methodNotFound("fly"))
        let answer = await agent.next()
        #expect(answer.id as? String == "a")
        #expect((answer.object["error"] as? [String: Any])?["message"] as? String == "Method not found: fly")
        #expect(answer.object["result"] == nil)
    }
}
