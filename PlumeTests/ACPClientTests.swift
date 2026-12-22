import Foundation
import Testing

@testable import Plume

@MainActor
struct ACPClientTests {
    private final class SentBox {
        var lines: [String] = []
    }

    private func makeClient() -> (ACPClient, () -> [String]) {
        let box = SentBox()
        let client = ACPClient { line in
            box.lines.append(line)
            return true
        }
        return (client, { box.lines })
    }

    @Test func correlatesOutOfOrderResponsesToMatchingRequests() async throws {
        let (client, sent) = makeClient()
        let first = Task { try await client.request("initialize") }
        let second = Task { try await client.request("session/new", params: .object(["cwd": .string("/tmp")])) }

        try await waitUntil { sent().count == 2 }
        let firstID = try #require(requestID(in: sent()[0]))
        let secondID = try #require(requestID(in: sent()[1]))

        // Reply out of order: second completes before first.
        client.receive(line: #"{"jsonrpc":"2.0","id":\#(secondID),"result":{"sessionId":"sess_2"}}"#)
        client.receive(line: #"{"jsonrpc":"2.0","id":\#(firstID),"result":{"protocolVersion":1}}"#)

        #expect(try await second.value == .object(["sessionId": .string("sess_2")]))
        #expect(try await first.value == .object(["protocolVersion": .number(1)]))
    }

    @Test func errorResponseThrowsServerFailure() async throws {
        let (client, sent) = makeClient()
        let call = Task { try await client.request("session/prompt") }

        try await waitUntil { !sent().isEmpty }
        let id = try #require(requestID(in: sent()[0]))
        client.receive(line: #"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32002,"message":"Not initialized"}}"#)

        let failure = await call.result.acpFailure()
        #expect(failure == .server(code: -32002, message: "Not initialized", data: nil))
    }

    @Test func preservesFIFONotificationOrderingAcrossOrderedEventsQueue() async throws {
        let (client, _) = makeClient()
        var received: [Int] = []
        client.onNotification = { method, params in
            if method == "session/update", let seq = params["seq"]?.intValue {
                received.append(seq)
            }
        }

        let total = 50
        for index in 0..<total {
            client.enqueueForTesting(#"{"jsonrpc":"2.0","method":"session/update","params":{"seq":\#(index)}}"#)
        }

        try await waitUntil { received.count == total }
        #expect(received == Array(0..<total))
    }

    @Test func unhandledServerRequestAutoRepliesWithMethodNotFound() throws {
        let (client, sent) = makeClient()
        client.receive(line: #"{"jsonrpc":"2.0","id":"srv_1","method":"fs/read_text_file","params":{"path":"/etc/hosts"}}"#)

        #expect(sent().count == 1)
        let reply = try JSONDecoder().decode(JSONValue.self, from: Data(sent()[0].utf8))
        #expect(reply["jsonrpc"] == .string("2.0"))
        #expect(reply["id"] == .string("srv_1"))
        #expect(reply["error"]?["code"] == .number(-32601))
        #expect(reply["error"]?["message"]?.stringValue?.contains("fs/read_text_file") == true)
    }

    @Test func handledServerRequestDoesNotAutoReply() {
        let (client, sent) = makeClient()
        var handledMethod: String?
        client.onServerRequest = { _, method, _ in
            handledMethod = method
            return true
        }
        client.receive(line: #"{"jsonrpc":"2.0","id":"srv_2","method":"session/request_permission","params":{}}"#)

        #expect(handledMethod == "session/request_permission")
        #expect(sent().isEmpty)
    }

    @Test func stopDrainsPendingContinuationsWithCancellationError() async throws {
        let (client, sent) = makeClient()
        let first = Task { try await client.request("initialize") }
        let second = Task { try await client.request("session/new") }

        try await waitUntil { sent().count == 2 }
        client.stop()

        if case .failure(let error) = await first.result {
            #expect(error is CancellationError)
        } else {
            Issue.record("expected CancellationError for first request")
        }
        if case .failure(let error) = await second.result {
            #expect(error is CancellationError)
        } else {
            Issue.record("expected CancellationError for second request")
        }
    }

    @Test func simulateExitDrainsPendingContinuationsAndFiresOnExit() async throws {
        let (client, sent) = makeClient()
        var exitedStatus: Int32?
        var exitedStderr: String?
        client.onExit = { status, stderr in
            exitedStatus = status
            exitedStderr = stderr
        }

        let inFlight = Task { try await client.request("session/prompt") }
        try await waitUntil { sent().count == 1 }

        client.simulateExit(status: 127, stderr: "zsh: command not found: agy")

        #expect(exitedStatus == 127)
        #expect(exitedStderr == "zsh: command not found: agy")
        #expect(await inFlight.result.acpFailure() == .exited(status: 127, message: "zsh: command not found: agy"))
    }

    @Test func requestWithNoTransportThrowsNotRunning() async {
        let client = ACPClient()
        await #expect(throws: ACPClient.Failure.notRunning) {
            try await client.request("initialize")
        }
    }

    @Test func writeLineCallingSimulateExitSynchronouslyAndReturningFalseResolvesOnce() async {
        final class Box {
            weak var client: ACPClient?
        }
        let box = Box()
        var exitFired = false
        let client = ACPClient { _ in
            box.client?.simulateExit(status: 1, stderr: "broken pipe")
            return false
        }
        box.client = client
        client.onExit = { _, _ in exitFired = true }

        let task = Task { try await client.request("initialize") }
        let failure = await task.result.acpFailure()
        #expect(exitFired)
        #expect(failure == .exited(status: 1, message: "broken pipe"))
    }

    private func requestID(in line: String) -> Int? {
        guard let data = line.data(using: .utf8),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return nil }
        return json["id"]?.intValue
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("condition never became true")
    }
}

private extension Result where Failure == Error {
    func acpFailure() -> ACPClient.Failure? {
        if case .failure(let error) = self {
            return error as? ACPClient.Failure
        }
        return nil
    }
}
