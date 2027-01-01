import Foundation
import Testing
@testable import LocDictEngines

/// The model lists shipped with the app must be there and complete.
@Suite struct ModelManifestResourceTests {
    @Test(arguments: [("cohere-nano", 22, 509_944_000), ("cohere-large", 22, 4_341_802_089), ("parakeet-ultra", 20, 632_314_500)])
    func everyModelHasItsList(name: String, files: Int, bytes: Int) throws {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json"))
        let document = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let list = try #require(document["files"] as? [[String: Any]])
        #expect(document["id"] as? String == name)
        #expect(list.count == files)
        #expect(list.compactMap { $0["bytes"] as? Int }.reduce(0, +) == bytes)
        #expect(list.allSatisfy { ($0["sha256"] as? String)?.count == 64 })
    }
}
