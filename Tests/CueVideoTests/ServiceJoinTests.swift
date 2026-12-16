import XCTest
import AVFoundation
@testable import CueVideo

/// Joining a service's recording files into one full-service file, keeping the sermon's own.
final class ServiceJoinTests: XCTestCase {

    func testFileNamesFromOBSPaths() {
        XCTAssertEqual(ServiceJoin.fileName("C:\\Users\\Booth\\Videos\\2026-12-20 10-02-00.mp4"), "2026-12-20 10-02-00.mp4")
        XCTAssertEqual(ServiceJoin.fileName("/Users/booth/Movies/2026-12-20 10-02-00.mov"), "2026-12-20 10-02-00.mov")
        XCTAssertNil(ServiceJoin.localURL("C:\\Videos\\..", folder: "/Volumes/Videos"))
        XCTAssertEqual(ServiceJoin.localURL("C:\\Videos\\a.mp4", folder: "/Volumes/Videos")?.path, "/Volumes/Videos/a.mp4")
    }

    func testPartsAreBeforeSermonAndAfter() {
        let names = ["2026-12-13 10-00-00.mp4", "2026-12-20 09-55-00.mp4", "2026-12-20 10-40-00.mp4",
                     "2026-12-20 11-20-00.mp4", "notes.txt"]
        XCTAssertEqual(ServiceJoin.parts(sermon: "2026-12-20 10-40-00.mp4", after: "2026-12-20 11-20-00.mp4", in: names),
                       ["2026-12-20 09-55-00.mp4", "2026-12-20 10-40-00.mp4", "2026-12-20 11-20-00.mp4"])
        // Stopped during the sermon: nothing after.
        XCTAssertEqual(ServiceJoin.parts(sermon: "2026-12-20 10-40-00.mp4", after: "2026-12-20 10-40-00.mp4", in: names),
                       ["2026-12-20 09-55-00.mp4", "2026-12-20 10-40-00.mp4"])
        // A file from last week is never taken as the start of this service.
        XCTAssertEqual(ServiceJoin.parts(sermon: "2026-12-20 09-55-00.mp4", after: nil, in: names), ["2026-12-20 09-55-00.mp4"])
    }

    func testOutputNameNeverReplacesAFile() {
        XCTAssertEqual(ServiceJoin.outputName(sermon: "2026-12-20 10-40-00.mp4", taken: []), "2026-12-20 Full service.mp4")
        XCTAssertEqual(ServiceJoin.outputName(sermon: "2026-12-20 10-40-00.mp4", taken: ["2026-12-20 Full service.mp4"]),
                       "2026-12-20 Full service 2.mp4")
    }

    /// Three one-second recordings (Tests/Fixtures/recordings) join into one three-second file.
    func testJoinsRecordingsEndToEnd() async throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/recordings")
        let names = try FileManager.default.contentsOfDirectory(atPath: fixtures.path).filter { $0.hasSuffix(".mp4") }.sorted()
        XCTAssertEqual(names.count, 3)
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("joined-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: out) }
        let problem = await ServiceJoin.join(names.map { fixtures.appendingPathComponent($0) }, to: out)
        XCTAssertNil(problem)
        let duration = try await AVURLAsset(url: out).load(.duration).seconds
        XCTAssertEqual(duration, 3, accuracy: 0.2)
    }
}
