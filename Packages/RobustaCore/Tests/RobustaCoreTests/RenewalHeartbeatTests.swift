import Foundation
import Testing
@testable import RobustaCore

struct RenewalHeartbeatTests {
    private let url = FileManager.default.temporaryDirectory
        .appending(path: "robusta-heartbeat-\(UUID().uuidString)/renew.started")

    @Test func neverStartedHasNoBeat() {
        #expect(!RenewalHeartbeat(url: url).hasBeat(since: .distantPast))
    }

    @Test func onlyABeatAfterTheRegistrationCounts() {
        let heartbeat = RenewalHeartbeat(url: url)
        let registration = Date()
        heartbeat.beat(at: registration.addingTimeInterval(-60))
        #expect(!heartbeat.hasBeat(since: registration))
        heartbeat.beat(at: registration.addingTimeInterval(1))
        #expect(heartbeat.hasBeat(since: registration))
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    @Test func unreadableContentHasNoBeat() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("lixo".utf8).write(to: url)
        #expect(!RenewalHeartbeat(url: url).hasBeat(since: .distantPast))
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}
