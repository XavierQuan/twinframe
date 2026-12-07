import AVFoundation
import Observation

/// One of the two video panes.
@MainActor
@Observable
final class ComparePane {
    enum State: Equatable {
        case loading
        case ready
        /// ffmpeg is making a preview clip.
        case preparing
        case failed(String)
    }

    let side: CompareRequest.Side
    @ObservationIgnored let player = AVPlayer()
    var state: State = .loading
    /// AVFoundation cannot play the file; a preview clip made by ffmpeg plays in its place.
    var isPreview = false
    /// The stretch of the file the current clip covers.
    @ObservationIgnored var window: PreviewWindow?
    @ObservationIgnored var prefetched: PreviewWindow?
    var muted: Bool {
        didSet { player.isMuted = muted }
    }
    /// Position in the file, in seconds; refreshed ten times a second.
    var fileTime = 0.0
    /// The video layer has a frame to show.
    var hasPicture = false

    init(side: CompareRequest.Side, muted: Bool) {
        self.side = side
        self.muted = muted
        player.isMuted = muted
        // Both files are local or on a mounted share; waiting on a buffer estimate only lets the two drift.
        player.automaticallyWaitsToMinimizeStalling = false
        player.actionAtItemEnd = .pause
    }

    /// Where the player is right now, as a time in the file.
    var currentFileTime: Double {
        let seconds = player.currentTime().seconds
        guard seconds.isFinite, player.currentItem != nil else { return fileTime }
        return (window?.start ?? 0) + seconds
    }
}

/// Plays two files side by side and keeps them in step.
///
/// The reference file is the clock. Ten times a second the second file's position is compared
/// with where the pair's time map says it should be; a difference above 0.15 s is corrected with
/// a seek. Where the reference shows content the other file lacks, the other file waits.
@MainActor
@Observable
final class ComparePlayer {
    let request: CompareRequest
    let map: PlaybackMap
    let reference: ComparePane
    let member: ComparePane

    /// What the user asked for; a pane can still be paused while it waits or loads.
    private(set) var isPlaying = false
    /// The position the scrubber shows, in the reference file's time.
    private(set) var referenceTime: Double
    private(set) var memberPosition: MemberPosition
    /// How often the second file was put back in step.
    private(set) var corrections = 0

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var pendingSeek: Double?
    @ObservationIgnored private var seeking = false
    @ObservationIgnored private var lastCorrection = Date.distantPast
    /// How long a corrective seek has been taking; the seek aims that far ahead.
    @ObservationIgnored private var seekLatency = 0.1
    @ObservationIgnored private var loaded = false

    init(request: CompareRequest, muted: Bool = false) {
        self.request = request
        map = PlaybackMap(map: request.map, markers: request.markers)
        reference = ComparePane(side: request.reference, muted: muted)
        // One soundtrack at a time by default; either side can be unmuted.
        member = ComparePane(side: request.member, muted: true)
        referenceTime = map.range.lowerBound
        memberPosition = map.position(at: map.range.lowerBound)
        reference.fileTime = referenceTime
        member.fileTime = memberPosition.time
    }

    var isReady: Bool { reference.state == .ready && member.state == .ready }

    // MARK: Loading

    /// Opens both files and shows the first matched moment.
    func load() async {
        guard !loaded else { return }
        loaded = true
        let started = Date()
        let asked = referenceTime
        async let first: Void = open(reference, at: referenceTime)
        async let second: Void = open(member, at: memberPosition.time)
        _ = await (first, second)
        func kind(_ pane: ComparePane) -> String {
            if case .failed(let message) = pane.state { return "failed: \(message)" }
            return pane.isPreview ? "preview" : "the file itself"
        }
        note("opened in \(String(format: "%.1f", Date().timeIntervalSince(started))) s: \(reference.side.letter) plays \(kind(reference)), \(member.side.letter) plays \(kind(member))")
        // A position chosen while the files were still opening.
        if referenceTime != asked { await settle(at: referenceTime) }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// For snapshots: the window as it looks once both files are open, without opening them.
    func showWithoutPlayers() {
        loaded = true
        reference.state = .ready
        member.state = .ready
    }

    func shutdown() {
        timer?.invalidate()
        timer = nil
        isPlaying = false
        for pane in [reference, member] {
            pane.player.pause()
            pane.player.replaceCurrentItem(with: nil)
        }
    }

    /// AVFoundation can open the file, it has a picture, and the picture can be decoded.
    static func canPlayDirectly(_ url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard (try? await asset.load(.isPlayable)) == true,
              let track = try? await asset.loadTracks(withMediaType: .video).first else { return false }
        return (try? await track.load(.isDecodable)) ?? false
    }

    private func open(_ pane: ComparePane, at fileTime: Double) async {
        pane.state = .loading
        guard FileManager.default.fileExists(atPath: pane.side.path) else {
            pane.state = .failed("The file is not reachable. The volume may not be mounted.")
            return
        }
        let url = URL(fileURLWithPath: pane.side.path)
        if await ComparePlayer.canPlayDirectly(url) {
            let item = AVPlayerItem(url: url)
            pane.player.replaceCurrentItem(with: item)
            if await waitUntilReady(item) {
                pane.isPreview = false
                pane.window = nil
                await seek(pane, toFile: fileTime)
                pane.state = .ready
                return
            }
        }
        await showPreview(pane, at: fileTime)
    }

    /// Makes (or finds) the preview clip that holds `fileTime` and puts the pane on that moment.
    private func showPreview(_ pane: ComparePane, at fileTime: Double) async {
        let window = PreviewWindow.around(fileTime, fileDuration: pane.side.duration)
        pane.isPreview = true
        pane.state = .preparing
        do {
            let url = try await PreviewCache.shared.preview(for: pane.side.path, window: window)
            let item = AVPlayerItem(url: url)
            pane.player.replaceCurrentItem(with: item)
            guard await waitUntilReady(item) else {
                pane.state = .failed("The preview could not be played.")
                return
            }
            pane.window = window
            await seek(pane, toFile: fileTime)
            pane.state = .ready
        } catch {
            pane.state = .failed((error as? LocalizedError)?.errorDescription ?? "\(error)")
        }
    }

    private func waitUntilReady(_ item: AVPlayerItem, timeout: TimeInterval = 20) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            switch item.status {
            case .readyToPlay: return true
            case .failed: return false
            default: try? await Task.sleep(for: .milliseconds(40))
            }
            if Task.isCancelled { return false }
        }
        return false
    }

    private func seek(_ pane: ComparePane, toFile fileTime: Double, tolerance: Double = 0) async {
        guard pane.player.currentItem != nil else { return }
        let clip = pane.window.map { $0.clipTime(forFile: fileTime) } ?? max(0, fileTime)
        let slack = CMTime(seconds: tolerance, preferredTimescale: 600)
        _ = await pane.player.seek(to: CMTime(seconds: clip, preferredTimescale: 600), toleranceBefore: slack, toleranceAfter: slack)
        pane.fileTime = pane.currentFileTime
    }

    // MARK: Controls

    func togglePlay() {
        if isPlaying { pause() } else { play() }
    }

    /// With `--verbose`: a line for what the player was asked to do, for smoke tests that press keys.
    private func note(_ text: String) {
        if Main.arguments.verbose { FileHandle.standardError.write(Data("compare: \(text)\n".utf8)) }
    }

    func play() {
        guard !isPlaying, reference.state == .ready else {
            if !isPlaying { note("play asked for while \(reference.side.letter) is not ready (\(reference.state))") }
            return
        }
        note("play at \(Fmt.playerTime(referenceTime))")
        isPlaying = true
        if referenceTime >= map.range.upperBound - 0.1 {
            // At the end: start over.
            seek(to: map.range.lowerBound)
        } else {
            resume()
        }
    }

    func pause() {
        if isPlaying {
            note("pause at \(Fmt.playerTime(reference.currentFileTime)), second file at \(Fmt.playerTime(member.currentFileTime))")
        }
        isPlaying = false
        reference.player.pause()
        member.player.pause()
    }

    /// Moves both files to the reference time `time`.
    func seek(to time: Double) {
        let target = map.clamp(time)
        note("seek to \(Fmt.playerTime(target))")
        referenceTime = target
        memberPosition = map.position(at: target)
        pendingSeek = target
        guard !seeking else { return }
        seeking = true
        Task { await finishSeeking() }
    }

    /// Carries out the newest requested position, then lets playback go on. While the scrubber
    /// is dragged, only the newest position is worth seeking to.
    private func finishSeeking() async {
        while let target = pendingSeek {
            pendingSeek = nil
            await settle(at: target)
        }
        seeking = false
        if isPlaying { resume() }
    }

    func step(_ seconds: Double) {
        seek(to: map.stepped(from: referenceTime, by: seconds))
    }

    func jumpToNextMarker() {
        if let marker = map.marker(after: referenceTime) { seek(to: marker) }
    }

    func jumpToPreviousMarker() {
        seek(to: map.marker(before: referenceTime) ?? map.range.lowerBound)
    }

    // MARK: Keeping in step

    /// Puts both panes on the reference time `target`, paused.
    private func settle(at target: Double) async {
        reference.player.pause()
        member.player.pause()
        await place(reference, atFile: target)
        await place(member, atFile: map.position(at: target).time)
    }

    private func place(_ pane: ComparePane, atFile fileTime: Double) async {
        if case .failed = pane.state { return }
        if pane.isPreview, let window = pane.window, !window.contains(fileTime) {
            await showPreview(pane, at: fileTime)
        } else {
            await seek(pane, toFile: fileTime)
        }
    }

    private func resume() {
        guard isPlaying, !seeking, reference.state == .ready else { return }
        reference.player.rate = 1
        follow(map.position(at: reference.currentFileTime))
    }

    private func tick() {
        reference.fileTime = reference.currentFileTime
        member.fileTime = member.currentFileTime
        guard !seeking, reference.state == .ready else { return }
        guard isPlaying else { return }
        let time = reference.fileTime
        referenceTime = map.clamp(time)
        if time >= map.range.upperBound - 0.03 || atEnd(reference) {
            // The end of what the two files share, or of the reference file itself.
            pause()
            return
        }
        if reference.isPreview, let window = reference.window {
            if !window.contains(time) {
                moveOn(reference, to: time)
                return
            }
            prefetch(reference, near: time)
        }
        let expected = map.position(at: time)
        memberPosition = expected
        follow(expected)
    }

    /// Makes the second file do what the map asks for this moment.
    private func follow(_ expected: MemberPosition) {
        guard member.state == .ready, isPlaying else { return }
        switch expected {
        case .playing(let time, let rate):
            if member.isPreview, let window = member.window {
                if !window.contains(time) {
                    moveOn(member, to: time)
                    return
                }
                prefetch(member, near: time)
            }
            if atEnd(member) { return }
            if member.player.rate == 0 || abs(Double(member.player.rate) - rate) > 0.001 {
                member.player.rate = Float(rate)
            }
            if PlaybackMap.correction(memberTime: member.currentFileTime, expected: expected) != nil, Date().timeIntervalSince(lastCorrection) > 0.6 {
                lastCorrection = Date()
                corrections += 1
                Task {
                    // Aim ahead by the time the seek itself takes, so the two meet when it is done.
                    let started = Date()
                    await seek(member, toFile: time + seekLatency * rate, tolerance: 0.03)
                    seekLatency = min(0.6, max(0.03, 0.5 * seekLatency + 0.5 * Date().timeIntervalSince(started)))
                    if isPlaying, memberPosition.isPlaying, !seeking { member.player.rate = Float(rate) }
                }
            }
        case .waiting(let time, _), .ended(let time):
            if member.player.rate != 0 { member.player.pause() }
            if PlaybackMap.correction(memberTime: member.currentFileTime, expected: expected) != nil, Date().timeIntervalSince(lastCorrection) > 0.6 {
                lastCorrection = Date()
                Task { await seek(member, toFile: time) }
            }
        }
    }

    /// The player has come to the end of what it can play, and there is no later clip to move on to.
    private func atEnd(_ pane: ComparePane) -> Bool {
        guard let item = pane.player.currentItem, item.duration.isNumeric else { return false }
        if pane.isPreview, pane.window?.isLast != true { return false }
        return pane.player.currentTime().seconds >= item.duration.seconds - 0.05
    }

    /// The pane's preview clip has run out: fetch the next one, then go on from the same moment.
    private func moveOn(_ pane: ComparePane, to fileTime: Double) {
        guard pane.state == .ready, !seeking else { return }
        seeking = true
        reference.player.pause()
        member.player.pause()
        if pendingSeek == nil { pendingSeek = referenceTime }
        Task {
            await showPreview(pane, at: fileTime)
            await finishSeeking()
        }
    }

    /// Starts making the next clip a while before the current one ends.
    private func prefetch(_ pane: ComparePane, near fileTime: Double) {
        guard let window = pane.window, window.end - fileTime < 20, let next = window.next(fileDuration: pane.side.duration),
              pane.prefetched != next else { return }
        pane.prefetched = next
        let path = pane.side.path
        Task.detached(priority: .utility) {
            _ = try? await PreviewCache.shared.preview(for: path, window: next)
        }
    }
}
