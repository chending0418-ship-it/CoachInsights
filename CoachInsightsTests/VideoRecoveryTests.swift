import AVFoundation
import SwiftData
import XCTest
@testable import CoachInsights

@MainActor final class VideoRecoveryTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private var library: URL { root.appendingPathComponent("Library") }

    // Encode a populated v1 record without the keys that earlier clients did not write.
    private func oldRecord() async throws -> (UUID, SessionSnapshot, URL) {
        let repo = try LibraryRepository(root: library)
        let session = try repo.create(name: "Legacy pair", sport: .pitching)
        let firstURL = root.appendingPathComponent("A.mov")
        let secondURL = root.appendingPathComponent("B.mov")
        try await FixtureFactory.video(at: firstURL, times: [0, 0.1, 0.3], duration: 0.5)
        try await FixtureFactory.video(at: secondURL, times: [0, 0.2, 0.4], duration: 0.6)
        let a = try await repo.importVideo(firstURL, into: session)
        let b = try await repo.importVideo(secondURL, into: session)
        var snapshot = try session.snapshot()
        let clip = try XCTUnwrap(snapshot.clips[a.id.uuidString])
        let anchor = MediaTime(seconds: 0.1)
        snapshot.annotations = [Annotation(videoID: a.id, kind: "line",
            points: [.init(x: 0.2, y: 0.3), .init(x: 0.4, y: 0.6)], range: clip)]
        snapshot.keyframes = [Keyframe(videoID: a.id, time: anchor, name: "出手")]
        snapshot.poseResults = [PoseResult(videoID: a.id, contentHash: a.contentHash,
            settings: snapshot.poseSettings, analyzedRange: clip, frames: [
                PoseFrame(time: anchor, joints: [PoseJoint(name: "leftElbow", position: .init(x: 0.4, y: 0.6), confidence: 0.9)])
            ])]
        snapshot.comparison = ComparisonSetup(leftVideoID: a.id, rightVideoID: b.id,
            leftAnchor: anchor, rightAnchor: MediaTime(seconds: 0.2),
            leftClip: clip, rightClip: try XCTUnwrap(snapshot.clips[b.id.uuidString]))
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
        for key in ["overlayVisibility", "poseConfigurations", "playbackRates"] { fields.removeValue(forKey: key) }
        session.snapshotData = try JSONSerialization.data(withJSONObject: fields)
        try repo.context.save()
        return (session.id, snapshot, firstURL)
    }

    private func reopened(_ id: UUID, in repo: LibraryRepository) throws -> AnalysisSession {
        try XCTUnwrap(repo.sessions().first { $0.id == id })
    }

    func testLegacyPairSurvivesLowSpaceMissingMediaAndRelink() async throws {
        let (id, expected, original) = try await oldRecord()
        let low = try LibraryRepository(root: library, availableBytes: { 0 })
        let record = try reopened(id, in: low)
        do {
            _ = try await low.importVideo(original, into: record)
            XCTFail("Expected the storage capacity check to reject the import")
        } catch { XCTAssertEqual(error as? StorageFailure, .insufficientSpace) }
        let repo = try LibraryRepository(root: library)
        let restored = try reopened(id, in: repo)
        XCTAssertEqual(try restored.snapshot(), expected)
        let a = try XCTUnwrap(repo.assets().first { $0.id == expected.videoIDs[0] })
        let url = try await repo.files.existingURL(a.relativePath)
        try FileManager.default.removeItem(at: url)
        let editor = AnalysisWorkspace(session: restored, repository: repo)
        await editor.reload()
        XCTAssertNotNil(editor.issue)
        XCTAssertNil(editor.frame)
        await editor.shutdown()
        let unavailable = ComparisonWorkspace(session: restored, repository: repo)
        await unavailable.load()
        XCTAssertNil(unavailable.range)
        XCTAssertTrue(unavailable.issue?.contains("A 路") == true)
        unavailable.play()
        XCTAssertFalse(unavailable.playing)
        await unavailable.shutdown()
        try await repo.recover()
        let retry = try LibraryRepository(root: library)
        let copy = try reopened(id, in: retry)
        XCTAssertEqual(try copy.snapshot(), expected)
        let relinked = try XCTUnwrap(retry.assets().first { $0.id == a.id })
        do {
            try await retry.relink(root.appendingPathComponent("B.mov"), asset: relinked)
            XCTFail("Relink accepted the wrong source")
        } catch { XCTAssertEqual(error as? StorageFailure, .contentMismatch) }
        try await retry.relink(original, asset: relinked)
        let bytes = try await retry.files.existingURL(relinked.relativePath)
        XCTAssertEqual(try Data(contentsOf: bytes), try Data(contentsOf: original))
        let pair = ComparisonWorkspace(session: copy, repository: retry)
        await pair.load()
        XCTAssertNotNil(pair.left.playback)
        XCTAssertNotNil(pair.right.playback)
        XCTAssertEqual(pair.setup, expected.comparison)
        await pair.shutdown()
        let final = try LibraryRepository(root: library)
        XCTAssertEqual(try reopened(id, in: final).snapshot(), expected)
    }

    func testMissingReplacementKeepsPlayablePairAndBothAnchors() async throws {
        let (id, expected, _) = try await oldRecord()
        let repo = try LibraryRepository(root: library)
        let record = try reopened(id, in: repo)
        let third = root.appendingPathComponent("missing.mov")
        try await FixtureFactory.video(at: third, times: [0, 0.25], duration: 1)
        let missing = try await repo.importVideo(third, into: record)
        let missingURL = try await repo.files.existingURL(missing.relativePath)
        try FileManager.default.removeItem(at: missingURL)

        let pair = ComparisonWorkspace(session: record, repository: repo)
        await pair.load()
        await pair.replace(missing.id, isLeft: false)
        XCTAssertNotNil(pair.issue)
        XCTAssertEqual(pair.right.selectedVideoID, expected.comparison?.rightVideoID)
        XCTAssertNotNil(pair.right.playback)
        XCTAssertEqual(pair.setup, expected.comparison)
        await pair.shutdown()
        let disk = try LibraryRepository(root: library)
        let snapshot = try reopened(id, in: disk).snapshot()
        XCTAssertEqual(snapshot.comparison, expected.comparison)
        XCTAssertEqual(snapshot.annotations, expected.annotations)
        XCTAssertEqual(snapshot.poseResults, expected.poseResults)

        let repaired = try XCTUnwrap(disk.assets().first { $0.id == missing.id })
        try await disk.relink(third, asset: repaired)
        let retry = ComparisonWorkspace(session: try reopened(id, in: disk), repository: disk)
        await retry.load()
        await retry.replace(repaired.id, isLeft: false)
        XCTAssertNil(retry.issue)
        XCTAssertEqual(retry.right.selectedVideoID, repaired.id)
        XCTAssertEqual(retry.setup?.leftAnchor, expected.comparison?.leftAnchor)
        XCTAssertEqual(retry.setup?.rightAnchor, try repaired.metadata().timeline.frames.first?.presentationTime)
        await retry.shutdown()
        let final = try LibraryRepository(root: library)
        XCTAssertEqual(try reopened(id, in: final).snapshot().comparison?.rightVideoID, repaired.id)
    }

    func testFailedEditorCommitPreservesLegacySnapshotAndRetryPersistsEdits() async throws {
        let (id, expected, _) = try await oldRecord()
        var rejectCommit = true
        let repo = try LibraryRepository(root: library, commitSnapshot: { context in
            if rejectCommit { throw CocoaError(.fileWriteOutOfSpace) }
            try context.save()
        })
        let editor = AnalysisWorkspace(session: try reopened(id, in: repo), repository: repo)
        await editor.reload(openVideo: false)
        var edited = expected
        edited.keyframes[0].name = "已修正"
        editor.snapshot = edited
        editor.save()
        XCTAssertNotNil(editor.saveIssue)
        XCTAssertEqual(editor.snapshot, edited)
        let afterFailure = try LibraryRepository(root: library)
        XCTAssertEqual(try reopened(id, in: afterFailure).snapshot(), expected)
        rejectCommit = false
        editor.save()
        XCTAssertNil(editor.saveIssue)
        await editor.shutdown()
        let afterRetry = try LibraryRepository(root: library)
        XCTAssertEqual(try reopened(id, in: afterRetry).snapshot(), edited)
    }
}
