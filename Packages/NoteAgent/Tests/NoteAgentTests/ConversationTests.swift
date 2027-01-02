import Foundation
import NoteAgent
import Testing

private let library = UUID()
private let path = "Iceland/Plan.md"

private actor Library: NoteLibrary {
    var valid = true
    var markdown = "Meet at noon."
    func useLongNote() { markdown = String(repeating: "long ", count: 30000) }
    var reads = 0
    var revokeOnRead = false

    func revokeDuringRead() { revokeOnRead = true }
    func checkAccess() throws {
        if !valid { throw AgentError.denied }
    }

    func search(_ query: String, in _: UUID) -> [Match] {
        [Match(path: path, snippet: query)]
    }

    func backlinks(to _: Note) -> [Match] { [] }

    func read(_ note: Note) -> Snapshot {
        reads += 1
        if revokeOnRead { valid = false }
        return Snapshot(revision: "revision-7", markdown: markdown)
    }
}

private actor Script {
    var replies: [Data]
    var requests: [Data] = []

    init(_ replies: [Data]) { self.replies = replies }

    func exchange(_ request: Data) throws -> Data {
        requests.append(request)
        guard !replies.isEmpty else { throw AgentError.invalidResponse }
        return replies.removeFirst()
    }

    nonisolated func session(_ host: Library, mode: Mode = .readOnly) throws -> Conversation {
        try Conversation(client: OpenRouter(model: "synthetic", exchange: { try await self.exchange($0) }), host: host,
                         libraries: [library: "Trips"], mode: mode)
    }
}

private func calls(_ tools: [(String, [String: String])], libraryID: UUID = library) throws -> Data {
    let calls: [[String: Any]] = try tools.map { tool in
        var fields = tool.1
        fields["library_id"] = libraryID.uuidString
        let args = try JSONEncoder().encode(fields)
        let function = ["name": tool.0, "arguments": String(decoding: args, as: UTF8.self)]
        return ["type": "function", "id": UUID().uuidString, "function": function]
    }
    let message: [String: Any] = ["role": "assistant", "content": NSNull(), "tool_calls": calls,
                                  "reasoning_details": [["type": "reasoning.encrypted", "data": "opaque"]]]
    return try JSONSerialization.data(withJSONObject: ["choices": [["finish_reason": "tool_calls", "message": message]]])
}

private let done = Data(#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"At noon."}}]}"#.utf8)

@Test func `search read and follow up`() async throws {
    let script = try Script([calls([("search", ["query": "ferry"])]), calls([("read_document", ["path": path])]), done, done])
    let session = try script.session(Library())
    let answer = try await session.send("Which ferry?")
    #expect(answer.text == "At noon.")
    #expect(answer.sources.map(\.path) == [path])
    #expect(answer.proposals.isEmpty)
    _ = try await session.send("Where?")
    let requests = await script.requests
    #expect(requests.count == 4)
    let request = try #require(JSONSerialization.jsonObject(with: requests[3]) as? [String: Any])
    let messages = try #require(request["messages"] as? [[String: Any]])
    #expect(messages.compactMap { $0["role"] as? String } == ["system", "user", "assistant", "tool", "assistant", "tool", "assistant", "user"])
    #expect(messages[2]["reasoning_details"] != nil)
    #expect((messages[5]["content"] as? String)?.contains("Meet at noon.") == true)
    let tools = try #require(request["tools"] as? [[String: Any]])
    #expect(tools.count == 3)
    #expect((request["provider"] as? [String: Any])?["data_collection"] as? String == "deny")
}

@Test func `rejects out of scope and unadvertised operations`() async throws {
    let host = Library()
    for reply in try [
        calls([("read_document", ["path": path])], libraryID: UUID()),
        calls([("propose_replacement", ["path": path, "markdown": "New"])]),
        calls([("exec", ["command": "no"])])
    ] {
        let session = try Script([reply]).session(host)
        await #expect(throws: AgentError.denied) { try await session.send("Read") }
    }
    #expect(await host.reads == 0)
    #expect(throws: AgentError.invalidCall) { try Note(library: library, path: "../private.md") }
}

@Test func `bad arguments allow a corrected call`() async throws {
    let host = Library()
    let script = try Script([calls([("read_document", ["path": path, "extra": "arg"])]),
                             calls([("read_document", ["path": path])]), done])
    let answer = try await script.session(host).send("Read")
    #expect(answer.sources.count == 1)
    #expect(await host.reads == 1)
}

@Test func `revocation stops replay`() async throws {
    let host = Library()
    await host.revokeDuringRead()
    let script = try Script([calls([("read_document", ["path": path])]), done])
    let session = try script.session(host)
    await #expect(throws: AgentError.denied) { try await session.send("When?") }
    #expect(await script.requests.count == 1)
}

@Test func `proposals require fresh reads and cannot commit`() async throws {
    let move = ("propose_move", ["path": path, "destination_path": "Archive/Plan.md"])
    let script = try Script([calls([("read_document", ["path": path]), move]), done, calls([move])])
    let session = try script.session(Library(), mode: .proposeChanges)
    let answer = try await session.send("Archive the plan")
    let proposal = try #require(answer.proposals.first)
    #expect(proposal.revision == "revision-7")
    let destination = try Note(library: library, path: "Archive/Plan.md")
    #expect(proposal.change == .move(to: destination))
    await #expect(throws: AgentError.staleRevision) { try await session.send("Again") }
}

@Test func `bounds calls and drops failed turns`() async throws {
    let batch = Array(repeating: ("read_document", ["path": path]), count: 17)
    let script = try Script([calls(batch), done])
    let host = Library()
    let session = try script.session(host)
    await #expect(throws: AgentError.budgetExceeded) { try await session.send("Discard this") }
    #expect(await host.reads == 0)
    _ = try await session.send("Retry")
    let last = try #require(await script.requests.last)
    #expect(!String(decoding: last, as: UTF8.self).contains("Discard this"))
    await session.end()
    await #expect(throws: AgentError.denied) { try await session.send("Again") }
}

@Test func `replacement is bound to original revision`() async throws {
    let script = try Script([calls([("read_document", ["path": path])]),
                             calls([("propose_replacement", ["path": path, "markdown": "Meet at dusk."])]), done])
    let session = try script.session(Library(), mode: .proposeChanges)
    let answer = try await session.send("Change noon to dusk")
    let proposal = try #require(answer.proposals.first)
    #expect(proposal.revision == "revision-7")
    #expect(proposal.change == .replace(markdown: "Meet at dusk."))
}

@Test func `rejects truncated answers`() async throws {
    let truncated = Data(#"{"choices":[{"finish_reason":"length","message":{"role":"assistant","content":"Partial"}}]}"#.utf8)
    let session = try Script([truncated]).session(Library())
    await #expect(throws: AgentError.invalidResponse) { try await session.send("When?") }
}

@Test func `long notes are marked partial and cannot authorize edits`() async throws {
    let host = Library()
    await host.useLongNote()
    let script = try Script([calls([("read_document", ["path": path])]), done])
    let answer = try await script.session(host).send("Read")
    #expect(answer.sources.isEmpty)
    let last = try #require(await script.requests.last)
    #expect(String(decoding: last, as: UTF8.self).contains("Truncated"))
}

@Test func `reserves the last request for an answer`() async throws {
    let batch = Array(repeating: ("search", ["query": "ferry"]), count: 16)
    let script = try Script([calls(batch), done])
    _ = try await script.session(Library()).send("Which ferry?")
    let last = try #require(await script.requests.last)
    let body = try #require(JSONSerialization.jsonObject(with: last) as? [String: Any])
    #expect(body["tool_choice"] as? String == "none")
}
