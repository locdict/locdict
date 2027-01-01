import Foundation
import Testing
@testable import LocDictAgent

@Suite struct AgentMessagesTests {
    @Test(arguments: [
        AgentRequest.hello(version: 1, key: "ldk1_abc"), .status, .models,
        .transcribe(language: "de"), .transcribe(language: nil), .cancel,
    ])
    func requestsSurviveTheWire(request: AgentRequest) throws {
        let data = try AgentProtocol.encode(request)
        #expect(try AgentProtocol.decode(AgentRequest.self, from: data) == request)
    }

    @Test(arguments: [
        AgentReply.welcome(version: 1, rights: [.status, .models]),
        .status(AgentStatus(engine: "cohere-nano", engineName: "Cohere Transcribe 2.0 Nano", busy: false)),
        .status(AgentStatus(engine: nil, engineName: nil, busy: true)),
        .models([AgentModel(id: "apple", name: "Apple", installed: true, selected: false)]),
        .started,
        .text(AgentText(index: 3, start: 91.5, end: 120, text: "Example text.")),
        .text(AgentText(index: 4, start: 120, end: 150, text: "***", gap: true)),
        .done(AgentSummary(sections: 5, gaps: 1, audioSeconds: 150, engine: "cohere-nano")),
        .error(.rightMissing),
    ])
    func repliesSurviveTheWire(reply: AgentReply) throws {
        let data = try AgentProtocol.encode(reply)
        #expect(try AgentProtocol.decode(AgentReply.self, from: data) == reply)
    }

    @Test func theWireFormatIsPlainJSONWithAType() throws {
        let data = try AgentProtocol.encode(AgentRequest.hello(version: 1, key: "k"))
        #expect(String(decoding: data, as: UTF8.self) == #"{"key":"k","type":"hello","version":1}"#)
        let error = try AgentProtocol.encode(AgentReply.error(.fileTooLarge))
        #expect(String(decoding: error, as: UTF8.self) == #"{"code":"file-too-large","type":"error"}"#)
    }

    @Test func aPathInAMessageHasNoEffect() throws {
        // The app never takes a path: unknown fields are simply not read.
        let data = Data(#"{"type":"transcribe","path":"/somewhere/secret.wav","file":"/x","language":"en"}"#.utf8)
        #expect(try AgentProtocol.decode(AgentRequest.self, from: data) == .transcribe(language: "en"))
    }

    @Test(arguments: [
        #"{"type":"shutdown"}"#, #"{"version":1}"#, #"{"type":"hello","version":"1","key":"k"}"#,
        #"{"type":"hello","version":1}"#, "[]", "", "not json", #"{"type":7}"#,
    ])
    func anythingElseIsMalformed(text: String) {
        #expect(throws: AgentMessageError.malformed) {
            try AgentProtocol.decode(AgentRequest.self, from: Data(text.utf8))
        }
    }

    @Test func theLimitsAreThoseOfTheSpecification() {
        let limits = AgentLimits.standard
        #expect(limits.maximumFileBytes == 2_147_483_648)
        #expect(limits.maximumAudioSeconds == 14_400)
        #expect(limits.maximumRunSeconds == 3_600)
    }
}

@Suite struct AccessTests {
    @Test func aNewAccessHasAKeyThatOnlyItsDigestRemembers() throws {
        let (grant, key) = AccessGrant.create(name: "Example Agent", mayTranscribe: false)
        #expect(grant.rights == [.status, .models])
        #expect(grant.keyDigest == key.digest)
        #expect(grant.keyDigest.count == 32)
        // Nothing stored for the access contains the key.
        let stored = String(decoding: try JSONEncoder().encode(grant), as: UTF8.self)
        #expect(!stored.contains(key.text))
        #expect(!stored.contains(String(key.text.dropFirst(5))))
    }

    @Test func transcribingIsGrantedSeparately() {
        #expect(!AccessGrant.create(name: "a", mayTranscribe: false).grant.allows(.transcribe))
        #expect(AccessGrant.create(name: "a", mayTranscribe: true).grant.allows(.transcribe))
        #expect(AccessGrant.create(name: "a", mayTranscribe: false).grant.allows(.status))
    }

    @Test func keysAreRandomAndHaveAFixedShape() throws {
        let keys = (0..<200).map { _ in AccessKey.generate() }
        #expect(Set(keys.map(\.text)).count == 200)
        #expect(keys.allSatisfy { $0.text.hasPrefix("ldk1_") && $0.text.count == 48 })
        #expect(keys.allSatisfy { AccessKey(text: $0.text) == $0 })
    }

    @Test(arguments: ["", "ldk1_", "ldk1_short", "other_" + String(repeating: "a", count: 43), "ldk1_" + String(repeating: "ä", count: 43), "ldk1_" + String(repeating: "a", count: 44)])
    func otherTextIsNotAKey(text: String) {
        #expect(AccessKey(text: text) == nil)
    }

    @Test func onlyTheRightKeyFindsItsAccess() {
        let first = AccessGrant.create(name: "first", mayTranscribe: true)
        let second = AccessGrant.create(name: "second", mayTranscribe: false)
        let grants = [first.grant, second.grant]
        #expect(AccessCheck.grant(for: first.key.text, among: grants)?.id == first.grant.id)
        #expect(AccessCheck.grant(for: second.key.text, among: grants)?.id == second.grant.id)
        #expect(AccessCheck.grant(for: AccessKey.generate().text, among: grants) == nil)
        #expect(AccessCheck.grant(for: "", among: grants) == nil)
        #expect(AccessCheck.grant(for: first.key.text + " ", among: grants) == nil)
    }

    @Test func aRemovedAccessIsGone() {
        let access = AccessGrant.create(name: "gone", mayTranscribe: true)
        #expect(AccessCheck.grant(for: access.key.text, among: []) == nil)
    }
}
