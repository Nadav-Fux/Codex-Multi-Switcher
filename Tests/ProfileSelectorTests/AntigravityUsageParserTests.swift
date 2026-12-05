@testable import CodexProfileCore
import Foundation
import Testing

/// Fixtures are JSON only; nothing here touches a real account, token or network.
@Suite("Antigravity quota parsing")
struct AntigravityUsageParserTests {
    private func parse(_ json: String) throws -> AntigravityUsageSnapshot {
        try AntigravityUsageReader.parse(Data(json.utf8), observedAt: Date(timeIntervalSince1970: 5_000_000),
                                         identity: "fixture-identity")
    }

    @Test("Equivalent Gemini ids map to the same family and window")
    func equivalentGeminiIDs() throws {
        let snapshot = try parse(#"""
        {"groups":[{"buckets":[
          {"bucketId":"gemini-experimental-5h","remainingFraction":0.8,"resetTime":"2027-01-01T12:00:00Z"},
          {"bucketId":"gemini_weekly","remainingFraction":0.7,"resetTime":"2027-01-02T12:00:00Z"}
        ]}]}
        """#)
        #expect(snapshot.buckets.count == 2)
        #expect(snapshot.buckets.allSatisfy { $0.family == .gemini })
        #expect(Set(snapshot.buckets.map(\.window)) == ["5h", "weekly"])
    }

    @Test("Each family and window is taken only once, even when the server renames its id")
    func duplicateFamilyAndWindow() throws {
        let snapshot = try parse(#"""
        {"groups":[{"buckets":[
          {"bucketId":"gemini-5h","remainingFraction":0.9904,"resetTime":"2027-01-01T12:00:00Z"},
          {"bucketId":"gemini-pro-5h","remainingFraction":0.5,"resetTime":"2027-01-01T12:00:00Z"},
          {"bucketId":"gemini_pro-weekly","remainingFraction":0.9226,"resetTime":"2027-01-02T12:00:00Z"},
          {"bucketId":"3p-5h","remainingFraction":1}
        ]}]}
        """#)
        #expect(snapshot.buckets.count == 3)
        #expect(snapshot.buckets.filter { $0.family == .gemini && $0.window == "5h" }.count == 1)
        #expect(snapshot.buckets.first { $0.family == .gemini && $0.window == "5h" }?.id == "gemini-5h")
        #expect(snapshot.buckets.first { $0.window == "5h" && $0.family == .nonGemini }?.remainingFraction == 1)
    }

    @Test("Unknown bucket ids are ignored without invalidating the known buckets")
    func unknownBucketIDs() throws {
        let snapshot = try parse(#"""
        {"groups":[{"buckets":[
          {"bucketId":"mystery-bucket"},
          {"bucketId":"gemini-weekly","remainingFraction":0.55,"resetTime":"2027-01-02T12:00:00Z"}
        ]}]}
        """#)
        #expect(snapshot.buckets.count == 1)
        #expect(snapshot.buckets.first?.window == "weekly")
    }
}
