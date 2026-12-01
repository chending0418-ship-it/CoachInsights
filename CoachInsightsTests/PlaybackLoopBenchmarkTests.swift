import XCTest
import AVFoundation
import UIKit
@testable import CoachInsights

@MainActor final class PlaybackLoopBenchmarkTests:XCTestCase {
    private func fingerprint(_ buffer: CVPixelBuffer) -> UInt64 {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        var hash: UInt64 = 14695981039346656037
        for y in 1...12 {
            for x in 1...12 {
                let offset = (y * height / 13) * stride + 4 * (x * width / 13)
                for channel in 0..<3 { hash = (hash ^ UInt64(base[offset + channel])) &* 1099511628211 }
            }
        }
        return hash
    }

    func testLoopSeams() async throws {
        #if DEBUG
        throw XCTSkip("Run measure_loop.py with the optimized original/candidate source")
        #else
        let root=URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let repo=try LibraryRepository(root:root.appendingPathComponent("Library")),session=try repo.create(name:"seam",sport:.batting)
        BenchmarkFixture.cleanAfterHostWork(self,root:root,repository:repo)
        let url=try XCTUnwrap(Bundle(for:Self.self).url(forResource:"Regression",withExtension:"mov"))
        let asset=try await repo.importVideo(url,into:session)
        let w=AnalysisWorkspace(session:session,repository:repo);await w.reload()
        for _ in 0..<500 { if w.frame != nil { break };try await Task.sleep(for:.milliseconds(10)) }
        let map=try asset.metadata().timeline
        w.snapshot.clips[asset.id.uuidString]=ClipRange(start:map.frames[0].presentationTime,end:map.frames[min(7,map.frames.count-1)].presentationTime)
        var reports:[String:[Double]] = [:]
        let window=UIWindow(frame:UIScreen.main.bounds),vc=UIViewController()
        window.windowScene=UIApplication.shared.connectedScenes.compactMap{$0 as? UIWindowScene}.first
        window.rootViewController=vc;window.makeKeyAndVisible();defer { window.isHidden=true;window.rootViewController=nil }
        let canvas=AnalysisCanvasView(frame:CGRect(x:0,y:80,width:320,height:240));vc.view.addSubview(canvas)
        for mode in ["plain","annotations","pose"] {
            w.snapshot.annotations=mode == "plain" ? []:(0..<20).map { i in Annotation(videoID:asset.id,kind:"line",points:[.init(x:0.1,y:Double(i)/30),.init(x:0.9,y:Double(i)/30)],range:w.clip) }
            w.snapshot.poseResults=mode == "pose" ? [PoseResult(videoID:asset.id,contentHash:asset.contentHash,settings:w.poseSettings,analyzedRange:w.clip,frames:map.frames.map{PoseFrame(time:$0.presentationTime,joints:BenchmarkFixture.poseJoints)})]:[]
            w.seek(frame:0)
            for _ in 0..<500 { if w.frame?.index==0 { break };try await Task.sleep(for:.milliseconds(5)) }
            w.rate=1;w.looping=true;w.play()
            let item=try XCTUnwrap(w.playback?.player.currentItem)
            let output=AVPlayerItemVideoOutput(pixelBufferAttributes:nil);item.add(output)
            var previousTime = -1.0,lastOutputWall=CACurrentMediaTime(),gapStart:Double?,gaps:[Double]=[]
            let deadline=CACurrentMediaTime()+30
            while gaps.count<20 && CACurrentMediaTime()<deadline {
                let time=w.playback!.player.currentTime(),now=CACurrentMediaTime()
                if output.hasNewPixelBuffer(forItemTime:time),output.copyPixelBuffer(forItemTime:time,itemTimeForDisplay:nil) != nil {
                    if time.seconds < previousTime-0.001,gapStart == nil { gapStart=lastOutputWall }
                    if let started=gapStart { gaps.append((now-started)*1000);gapStart=nil }
                    previousTime=time.seconds;lastOutputWall=now
                    canvas.playerLayer.player=w.playback?.player;canvas.live=true;canvas.image=w.frame?.image;canvas.imageSize=w.metadata!.displaySize;canvas.annotations=w.visibleAnnotations;canvas.pose=w.currentPose;canvas.setNeedsLayout();canvas.setNeedsDisplay();CATransaction.flush()
                }
                try await Task.sleep(for:.milliseconds(5))
            }
            item.remove(output);w.pause();XCTAssertEqual(gaps.count,20)
            reports[mode]=gaps
            let a=XCTAttachment(image:UIGraphicsImageRenderer(size:vc.view.bounds.size).image { _ in vc.view.drawHierarchy(in:vc.view.bounds,afterScreenUpdates:true) });a.name="loop-"+mode;a.lifetime = .keepAlways;add(a)
        }
        w.stopAndSave()
        let ordinary=root.appendingPathComponent("1080p.mov")
        try await BenchmarkFixture.video(at:ordinary,times:(0..<120).map{Double($0)/60},duration:2,size:CGSize(width:1920,height:1080))
        let ordinaryAsset=try await repo.importVideo(ordinary,into:session)
        var cacheReports:[String:[Double]] = [:]
        var openReports: [String: [Double]] = [:]
        var rateReports: [String: [Double]] = [:]
        for (name,source) in [("4K",asset),("1080p",ordinaryAsset)] {
            let value=AnalysisWorkspace(session:session,repository:repo);value.selectedVideoID=source.id;await value.reload();value.fullClip()
            value.snapshot.annotations=[];value.snapshot.poseResults=[]
            func settle(_ target:Int) async throws {
                for _ in 0..<1000 { if value.frame?.index==target { return };try await Task.sleep(for:.milliseconds(5)) }
                XCTFail("Exact frame did not settle");throw MediaFailure.readFailed
            }
            func render() async throws {
                canvas.playerLayer.player=value.playback?.player;canvas.live=false;canvas.image=value.frame?.image;canvas.imageSize=value.metadata!.displaySize;canvas.annotations=[];canvas.pose=nil
                canvas.setNeedsLayout();canvas.layoutIfNeeded();canvas.setNeedsDisplay();CATransaction.flush()
                try await Task.sleep(for:.milliseconds(17))
                _=UIGraphicsImageRenderer(size:canvas.bounds.size).image { canvas.layer.render(in:$0.cgContext) }
            }
            value.seek(frame:0);try await settle(0);value.seek(frame:1);try await settle(1)
            for i in 0..<100 {
                let target=i%2,start=CACurrentMediaTime();value.seek(frame:target);try await settle(target);try await render()
                cacheReports[name+".warm",default:[]].append((CACurrentMediaTime()-start)*1000)
            }
            for i in 0..<100 {
                value.cancelFrameRequest();await value.provider?.clear()
                let target=2+i%2,start=CACurrentMediaTime();value.seek(frame:target);try await settle(target);try await render()
                cacheReports[name+".uncached",default:[]].append((CACurrentMediaTime()-start)*1000)
            }
            let rateSamples = try await measureRates(in: value, name: name)
            rateReports.merge(rateSamples) { $0 + $1 }
            value.stopAndSave()
            let original = try await repo.files.existingURL(source.relativePath)
            let opening = try await measureOpening(original, name: name, root: root, canvas: canvas)
            openReports.merge(opening) { $0 + $1 }
        }
        var report = try await measureDualLoops(session: session, repository: repo, first: asset, second: ordinaryAsset)
        report["rawFirstOutputAfterRateMS"] = rateReports
        report["rawOpenMS"] = openReports
        report["rawOutputGapMS"] = reports
        report["rawSeekMS"] = cacheReports
        report["note"] = "Loop gaps include the normal frame interval and repositioning. Timestamps and fingerprints come from AVPlayerItemVideoOutput."
        try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:URL.documentsDirectory.appendingPathComponent("playback-loop.json"))
        #endif
    }
    private func measureRates(in editor: AnalysisWorkspace, name: String) async throws -> [String: [Double]] {
        let player = try XCTUnwrap(editor.playback?.player)
        let item = try XCTUnwrap(player.currentItem)
        let format = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: format)
        item.add(output)
        defer { item.remove(output) }
        editor.rate = 1
        editor.play()
        func nextPixels(after previous: UInt64?) async throws -> UInt64? {
            let deadline = CACurrentMediaTime() + 5
            while CACurrentMediaTime() < deadline {
                let time = player.currentTime()
                if output.hasNewPixelBuffer(forItemTime: time),
                   let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
                    let pixels = fingerprint(buffer)
                    if pixels != previous { return pixels }
                }
                try await Task.sleep(for: .milliseconds(3))
            }
            XCTFail("No changed decoded output for five seconds: "+name+" at "+String(editor.rate)+"×")
            return nil
        }
        var samples: [String: [Double]] = [:]
        guard var previous = try await nextPixels(after: nil) else { return samples }
        for _ in 0..<6 {
            for rate in [1.0, 0.5, 0.25, 0.1, 0.05] {
                let start = CACurrentMediaTime()
                editor.rate = rate
                editor.play()
                guard let pixels = try await nextPixels(after: previous) else { return samples }
                previous = pixels
                samples[name + "." + String(rate), default: []].append((CACurrentMediaTime() - start) * 1000)
            }
        }
        return samples
    }

    // Each pair uses a new library so previous thumbnail writers cannot warm its first opening.
    private func measureOpening(_ originalURL: URL, name: String, root: URL,
                                canvas: AnalysisCanvasView) async throws -> [String: [Double]] {
        var openReports: [String: [Double]] = [:]
        for _ in 0..<20 {
            let coldRepo = try LibraryRepository(root: root.appendingPathComponent(UUID().uuidString))
            let record = try coldRepo.create(name: "Open", sport: .batting)
            _ = try await coldRepo.importVideo(originalURL, into: record)
            for state in ["cold", "warm"] {
                let opening = AnalysisWorkspace(session: record, repository: coldRepo)
                let start = CACurrentMediaTime()
                await opening.reload()
                let deadline = start + 6
                while opening.frame == nil && CACurrentMediaTime() < deadline {
                    try await Task.sleep(for: .milliseconds(3))
                }
                let frame = try XCTUnwrap(opening.frame)
                XCTAssertEqual(frame.index, 0)
                canvas.live = false
                canvas.playerLayer.player = opening.playback?.player
                canvas.image = frame.image
                canvas.imageSize = try XCTUnwrap(opening.metadata).displaySize
                canvas.setNeedsLayout(); canvas.layoutIfNeeded(); canvas.setNeedsDisplay()
                CATransaction.flush()
                try await Task.sleep(for: .milliseconds(17))
                _ = UIGraphicsImageRenderer(size: canvas.bounds.size).image { canvas.layer.render(in: $0.cgContext) }
                openReports[name + "." + state, default: []].append((CACurrentMediaTime() - start) * 1000)
                if state == "cold" {
                    let limit = CACurrentMediaTime() + 8
                    while opening.thumbnails.count < 12 && CACurrentMediaTime() < limit {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    XCTAssertEqual(opening.thumbnails.count, 12)
                }
                opening.stopAndSave()
            }
        }
        return openReports
    }

    // Both outputs use one host instant. Record the clocks and decoded PTS separately.
    private func measureDualLoops(session: AnalysisSession, repository repo: LibraryRepository,
                                  first asset: VideoAsset, second ordinaryAsset: VideoAsset) async throws -> [String: Any] {
        let firstMap = try asset.metadata().timeline
        let secondMap = try ordinaryAsset.metadata().timeline
        let firstClip = ClipRange(start: firstMap.frames[0].presentationTime, end: MediaTime(seconds: 0.45))
        let secondClip = ClipRange(start: secondMap.frames[0].presentationTime, end: MediaTime(seconds: 0.45))
        var saved = try session.snapshot()
        saved.comparison = ComparisonSetup(leftVideoID: asset.id, rightVideoID: ordinaryAsset.id,
            leftAnchor: firstClip.start, rightAnchor: secondClip.start, leftClip: firstClip, rightClip: secondClip)
        try repo.save(session, snapshot: saved)
        let pair = ComparisonWorkspace(session: session, repository: repo)
        await pair.load()
        let leftPlayer = try XCTUnwrap(pair.left.playback?.player)
        let rightPlayer = try XCTUnwrap(pair.right.playback?.player)
        let leftItem = try XCTUnwrap(leftPlayer.currentItem)
        let rightItem = try XCTUnwrap(rightPlayer.currentItem)
        let leftOutput = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        let rightOutput = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        leftItem.add(leftOutput); rightItem.add(rightOutput)
        var previousLeft = -1.0, previousRight = -1.0
        var leftWraps = 0, rightWraps = 0
        var visibleDelta: [Double] = [], clockDelta: [Double] = []
        var ptsTrace: [[Double]] = []
        let start = CACurrentMediaTime()
        pair.play()
        while min(leftWraps, rightWraps) < 20 && CACurrentMediaTime() - start < 45 {
            let host = CACurrentMediaTime()
            let leftTime = leftOutput.itemTime(forHostTime: host)
            let rightTime = rightOutput.itemTime(forHostTime: host)
            if pair.playing, leftTime.isNumeric, rightTime.isNumeric {
                var leftPTS = CMTime.invalid, rightPTS = CMTime.invalid
                let leftBuffer = leftOutput.copyPixelBuffer(forItemTime: leftTime, itemTimeForDisplay: &leftPTS)
                let rightBuffer = rightOutput.copyPixelBuffer(forItemTime: rightTime, itemTimeForDisplay: &rightPTS)
                if leftBuffer != nil && leftPTS.isNumeric {
                    if previousLeft - leftPTS.seconds > 0.15 { leftWraps += 1 }
                    previousLeft = leftPTS.seconds
                }
                if rightBuffer != nil && rightPTS.isNumeric {
                    if previousRight - rightPTS.seconds > 0.15 { rightWraps += 1 }
                    previousRight = rightPTS.seconds
                }
                if leftBuffer != nil && rightBuffer != nil && leftPTS.isNumeric && rightPTS.isNumeric {
                    visibleDelta.append(abs(leftPTS.seconds - firstClip.start.seconds - rightPTS.seconds + secondClip.start.seconds) * 1000)
                    clockDelta.append(abs(leftTime.seconds - firstClip.start.seconds - rightTime.seconds + secondClip.start.seconds) * 1000)
                    ptsTrace.append([host - start, leftPTS.seconds, rightPTS.seconds])
                }
            }
            try await Task.sleep(for: .milliseconds(8))
        }
        pair.pause(); pair.left.stopAndSave(); pair.right.stopAndSave()
        leftItem.remove(leftOutput); rightItem.remove(rightOutput)
        XCTAssertGreaterThanOrEqual(min(leftWraps, rightWraps), 20)
        XCTAssertGreaterThan(visibleDelta.count, 20)
        return ["dualDecodedDeltaMS": visibleDelta, "dualClockDeltaMS": clockDelta,
                "dualOutputTraceSeconds": ptsTrace, "dualWrapCounts": [leftWraps, rightWraps]]
    }

}
