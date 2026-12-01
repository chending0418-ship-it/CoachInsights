import SwiftUI
import AVFoundation

@MainActor final class ComparisonWorkspace: ObservableObject {
    let session:AnalysisSession
    let repository:LibraryRepository
    @Published var left:AnalysisWorkspace
    @Published var right:AnalysisWorkspace
    @Published var setup:ComparisonSetup?
    @Published var time:Double=0
    @Published var playing=false
    @Published var issue:String?
    @Published var loop=true
    @Published var drift:Double=0
    @Published var independent=false
    /// New comparisons follow their window until a user chooses a fixed layout.
    /// Existing snapshots keep their saved layout; no migration or new persisted
    /// preference is inferred from a legacy horizontal/vertical value.
    @Published private(set) var followsWindow = true
    private var dual:DualPlaybackCoordinator?
    private var task:Task<Void,Never>?
    private var ticker:Task<Void,Never>?
    private var replacementRequests: [Bool: UUID] = [:]
    init(session:AnalysisSession,repository:LibraryRepository) {
        self.session=session;self.repository=repository
        left=AnalysisWorkspace(session:session,repository:repository);right=AnalysisWorkspace(session:session,repository:repository)
        left.externallyClocked=true;right.externallyClocked=true
    }
    var range:ClosedRange<Double>? { dual?.clock.commonRange }
    func refreshAssets() async {
        for w in [left,right] {
            let view=w.viewSettings,clip=w.clip
            w.snapshot=(try? session.snapshot()) ?? w.snapshot
            if w.metadata != nil { w.snapshot.views[w.key]=view;w.snapshot.clips[w.key]=clip }
            w.assets=(try? repository.assets().filter{w.snapshot.videoIDs.contains($0.id)}.sorted{$0.createdAt<$1.createdAt}) ?? w.assets
        }
    }
    func load(initialVideoID:UUID?=nil,secondVideoID:UUID?=nil) async {
        replacementRequests.removeAll()
        pause()
        dual = nil
        do {
            await left.reload(openVideo:false);await right.reload(openVideo:false)
            let snapshot=try session.snapshot()
            guard let first=left.assets.first(where:{$0.id==initialVideoID}) ?? left.assets.first else { return }
            let saved=snapshot.comparison
            if secondVideoID == nil,let saved,(initialVideoID == nil || saved.leftVideoID == initialVideoID) { setup=saved;followsWindow=saved.automaticLayout ?? false }
            else {
                guard let second=left.assets.first(where:{$0.id==secondVideoID && $0.id != first.id}) ?? left.assets.first(where:{$0.id != first.id}) else { await left.select(first.id);setup=nil;return }
                let a=try first.metadata(),b=try second.metadata()
                let rightClip=snapshot.clips[second.id.uuidString] ?? ClipRange(start:b.timeline.frames[0].presentationTime,end:b.timeline.duration)
                setup=ComparisonSetup(leftVideoID:first.id,rightVideoID:second.id,
                    leftAnchor:snapshot.playheads[first.id.uuidString] ?? a.timeline.frames[0].presentationTime,rightAnchor:rightClip.start,
                    leftClip:snapshot.clips[first.id.uuidString] ?? ClipRange(start:a.timeline.frames[0].presentationTime,end:a.timeline.duration),
                    rightClip:rightClip,rate:snapshot.playbackRates[first.id.uuidString] ?? 1,
                    leftView:snapshot.views[first.id.uuidString] ?? ViewSettings(),rightView:snapshot.views[second.id.uuidString] ?? ViewSettings())
                setup?.automaticLayout = true
                followsWindow=true
            }
            guard let setup else { return }
            await left.select(setup.leftVideoID);await right.select(setup.rightVideoID)
            left.snapshot.views[left.key]=setup.leftView;right.snapshot.views[right.key]=setup.rightView
            left.snapshot.clips[left.key]=setup.leftClip;right.snapshot.clips[right.key]=setup.rightClip
            left.externalSave={ [weak self] snapshot in self?.viewChanged(snapshot,isLeft:true) }
            right.externalSave={ [weak self] snapshot in self?.viewChanged(snapshot,isLeft:false) }
            rebuild();seek(0);save()
        } catch { issue=error.localizedDescription }
    }
    var layoutChoice: String { followsWindow ? "automatic" : (setup?.layout ?? "horizontal") }
    static func automaticLayout(width: CGFloat, height: CGFloat) -> String {
        height > width ? "vertical" : "horizontal"
    }
    func adaptLayout(width:CGFloat,height:CGFloat) {
        guard followsWindow, width > 0, height > 0, setup != nil else { return }
        let layout = Self.automaticLayout(width: width, height: height)
        guard setup?.layout != layout else { return }
        // Layout changes never rebuild the playback clock or seek either side.
        setup?.layout = layout; save()
    }
    func selectLayout(_ choice: String, width: CGFloat, height: CGFloat) {
        guard ["automatic", "horizontal", "vertical"].contains(choice), setup != nil else { return }
        followsWindow = choice == "automatic"
        setup?.automaticLayout = followsWindow
        if !followsWindow { setup?.layout = choice }
        else if width > 0, height > 0 { setup?.layout = Self.automaticLayout(width: width, height: height) }
        save()
    }
    func independentSeek(_ seconds:Double,isLeft:Bool) {
        let channel = isLeft ? left : right
        if !independent || !channel.scrubbing { pause(); independent = true }
        channel.scrub(to: seconds)
        if let setup,let range {
            let anchor=isLeft ? setup.leftAnchor:setup.rightAnchor
            time=min(range.upperBound,max(range.lowerBound,seconds-anchor.seconds))
        }
    }
    func frameOffset(_ delta:Int,isLeft:Bool) {
        let w=isLeft ? left:right
        guard let map=w.metadata?.timeline else { return }
        let current=isLeft ? setup?.leftAnchor:setup?.rightAnchor
        let start=map.nearestFrame(to:current ?? MediaTime(seconds:w.time))
        let next=map.steppedIndex(from:start,by:delta)
        offset(map.frames[next].presentationTime.seconds-map.frames[start].presentationTime.seconds,isLeft:isLeft)
    }
    func setRate(_ value:Double) {
        guard [1.0,0.5,0.25,0.1,0.05].contains(value) else { return }
        setup?.rate=value
        if playing,let dual { dual.left.player.rate=Float(value);dual.right.player.rate=Float(value) }
        save()
    }
    func resumeFrames() { left.resumeFrame();right.resumeFrame() }
    func shutdown() async { replacementRequests.removeAll();let pending=[task,ticker].compactMap{$0};pause();for worker in pending { await worker.value };await left.shutdown();await right.shutdown();save();task=nil;ticker=nil }
    func stopAndSave() { replacementRequests.removeAll();pause();left.stopAndSave();right.stopAndSave();save() }
    func replace(_ id: UUID, isLeft: Bool) async {
        guard setup != nil else { return }
        pause()
        let request = UUID()
        replacementRequests[isLeft] = request
        let candidate = AnalysisWorkspace(session: session, repository: repository)
        candidate.externallyClocked = true
        // A speculative channel must never save the shared session on cancellation.
        candidate.externalSave = { _ in }
        await candidate.reload(openVideo: false)
        await candidate.select(id)
        guard replacementRequests[isLeft] == request else { await candidate.shutdown(); return }
        replacementRequests[isLeft] = nil
        guard var setup, let metadata = candidate.metadata else {
            issue = candidate.issue ?? StorageFailure.missingMedia.localizedDescription
            await candidate.shutdown()
            return
        }

        pause()
        let previous = isLeft ? left : right
        let clip = ClipRange(start: metadata.timeline.frames[0].presentationTime, end: metadata.timeline.duration)
        let view = ViewSettings()
        candidate.snapshot.views[candidate.key] = view
        candidate.snapshot.clips[candidate.key] = clip
        if isLeft {
            setup.leftVideoID = id; setup.leftAnchor = clip.start; setup.leftClip = clip; setup.leftView = view
            left = candidate
        } else {
            setup.rightVideoID = id; setup.rightAnchor = clip.start; setup.rightClip = clip; setup.rightView = view
            right = candidate
        }
        self.setup = setup
        candidate.externalSave = { [weak self] in self?.viewChanged($0, isLeft: isLeft) }
        previous.externalSave = { _ in }
        rebuild(); seek(0); save()
        await previous.shutdown()
    }
    func anchor(isLeft:Bool) {
        pause();guard var setup else { return }
        if isLeft { setup.leftAnchor=left.metadata?.timeline.frames[left.frameIndex].presentationTime ?? MediaTime(seconds:left.time) } else { setup.rightAnchor=right.metadata?.timeline.frames[right.frameIndex].presentationTime ?? MediaTime(seconds:right.time) }
        self.setup=setup;rebuild();seek(0);save()
    }
    func offset(_ delta:Double,isLeft:Bool) {
        guard var setup else { return };pause()
        if isLeft { setup.leftAnchor=MediaTime(seconds:min(setup.leftClip.end.seconds,max(setup.leftClip.start.seconds,setup.leftAnchor.seconds+delta))) }
        else { setup.rightAnchor=MediaTime(seconds:min(setup.rightClip.end.seconds,max(setup.rightClip.start.seconds,setup.rightAnchor.seconds+delta))) }
        self.setup=setup;rebuild();seek(0);save()
    }
    func trim(isLeft:Bool,start:Bool) {
        pause();guard var setup else { return };let w=isLeft ? left:right
        if start { w.markStart() } else { w.markEnd() }
        if isLeft { setup.leftClip=w.clip } else { setup.rightClip=w.clip }
        self.setup=setup;rebuild();seek(time);save()
    }
    func beginSharedScrub() {
        guard range != nil else { return }
        pause()
        independent = false
        left.beginScrubbing()
        right.beginScrubbing()
    }

    func scrubShared(to value: Double) {
        guard let range, let indices = dual?.frameIndices(at: value) else { return }
        if !left.scrubbing || !right.scrubbing { beginSharedScrub() }
        time = min(range.upperBound, max(range.lowerBound, value))
        left.scrub(toFrame: indices.0)
        right.scrub(toFrame: indices.1)
    }

    func finishSharedScrub() {
        guard !independent, left.scrubbing || right.scrubbing else { return }
        // Decode exactly once per channel at the final common-clock position.
        seek(time)
        save()
    }

    func seek(_ value:Double) {
        pause();independent=false;guard let dual,let range=range,let indices=dual.frameIndices(at:value) else { return }
        time=min(range.upperBound,max(range.lowerBound,value));left.seek(frame:indices.0);right.seek(frame:indices.1)
    }
    func step(_ delta:Int) {
        guard let map=left.metadata?.timeline,let setup else { return }
        let index=map.steppedIndex(from:left.frameIndex,by:delta)
        seek(map.frames[index].presentationTime.seconds-setup.leftAnchor.seconds)
    }
    func play() {
        guard let dual,let setup,let range else { return }
        pause();independent=false;if left.scrubbing { left.endScrubbing() };if right.scrubbing { right.endScrubbing() }
        if time>=range.upperBound-0.001 { time=range.lowerBound }
        task=Task { [weak self] in
            guard let self else { return }
            do {
                left.cancelFrameRequest();right.cancelFrameRequest()
                try await dual.prepare(at:time);try Task.checkCancellation()
                left.cancelFrameRequest();right.cancelFrameRequest()
                if let indices=dual.frameIndices(at:time) { left.frameIndex=indices.0;right.frameIndex=indices.1 }
                try dual.start(at:time,rate:Float(setup.rate));playing=true;left.playing=true;right.playing=true
                ticker=Task { [weak self] in
                    guard let self else { return }
                    var refresh=0
                    while !Task.isCancelled && playing {
                        do { try await Task.sleep(for:.milliseconds(33)) } catch { return }
                        guard !Task.isCancelled else { return }
                        let observed=dual.left.player.currentTime().seconds-setup.leftAnchor.seconds
                        time=min(range.upperBound,max(range.lowerBound,observed));drift=dual.drift
                        if observed>=range.upperBound-0.000001 {
                            let shouldLoop=self.loop;pause()
                            if shouldLoop { time=range.lowerBound;play() } else { seek(range.upperBound) }
                            return
                        }
                        let a=left.metadata?.timeline.frames[safe:left.frameIndex]?.duration.seconds ?? 1/30
                        let b=right.metadata?.timeline.frames[safe:right.frameIndex]?.duration.seconds ?? 1/30
                        let tolerance=max(0.001,min(0.035,min(a,b)*0.9))
                        refresh+=1
                        if refresh%6 == 0 { do { try await dual.correctIfNeeded(tolerance:tolerance) } catch { guard !Task.isCancelled else { return };issue=error.localizedDescription;pause() } }
                    }
                }
            } catch is CancellationError {} catch { if !Task.isCancelled { issue=error.localizedDescription } }
        }
    }
    func pause() {
        if playing,let setup,let range,let current=left.playback?.player.currentTime().seconds,current.isFinite {
            time=min(range.upperBound,max(range.lowerBound,current-setup.leftAnchor.seconds))
        }
        task?.cancel();ticker?.cancel();dual?.pause();playing=false;left.pause();right.pause()
    }
    func save() {
        guard let setup else { return }
        do { var snapshot=try session.snapshot();snapshot.comparison=setup;try repository.save(session,snapshot:snapshot) }
        catch { issue=error.localizedDescription }
    }
    func changedSetup() { followsWindow=false;setup?.automaticLayout=false;pause();rebuild();save() }
    private func viewChanged(_ snapshot:SessionSnapshot,isLeft:Bool) {
        guard var setup else { return }
        if isLeft { setup.leftView=snapshot.views[left.key] ?? ViewSettings() }
        else { setup.rightView=snapshot.views[right.key] ?? ViewSettings() }
        self.setup=setup;save()
    }
    private func rebuild() {
        guard let setup else { dual = nil; return }
        guard let a = left.playback, let b = right.playback else {
            dual = nil
            let side = left.playback == nil ? "A" : "B"
            let reason = (left.playback == nil ? left.issue : right.issue) ?? StorageFailure.missingMedia.localizedDescription
            issue = "\(side) 路素材无法打开。\(reason)"
            return
        }
        let clock=ComparisonClock(leftAnchor:setup.leftAnchor.seconds,rightAnchor:setup.rightAnchor.seconds,
                                  leftRange:setup.leftClip.start.seconds...setup.leftClip.end.seconds,
                                  rightRange:setup.rightClip.start.seconds...setup.rightClip.end.seconds)
        dual=DualPlaybackCoordinator(left:a,right:b,clock:clock)
        if clock.commonRange == nil { issue="两路没有共同可播放区间，请调整片段或同步点。" } else { issue=nil }
    }
    deinit { task?.cancel();ticker?.cancel() }
}
