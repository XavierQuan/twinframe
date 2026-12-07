import AVFoundation
import AppKit
import SwiftUI

/// The Compare window: two files of a group side by side, playing in step.
struct CompareWindow: View {
    static let id = "compare"

    var request: CompareRequest?

    @Environment(\.isSnapshot) private var isSnapshot
    @State private var player: ComparePlayer?

    var body: some View {
        Group {
            if let player {
                CompareView(player: player)
            } else {
                EmptyState(symbol: "play.rectangle.on.rectangle", title: "Nothing to compare",
                           message: "Open this window with Compare… on a pair of files, in a group or in the Review queue.")
            }
        }
        .frame(minWidth: 820, minHeight: 470)
        .navigationTitle(request.map { "Compare \($0.reference.letter) and \($0.member.letter)" } ?? "Compare")
        .task(id: request) {
            player?.shutdown()
            guard let request else {
                player = nil
                return
            }
            // An unattended smoke test makes no sound.
            let fresh = ComparePlayer(request: request, muted: Main.arguments.outOfSight)
            player = fresh
            // Snapshots show the window with stored keyframes in the panes; no file is opened and no preview is made.
            if isSnapshot { fresh.showWithoutPlayers() } else { await fresh.load() }
        }
        .onDisappear { player?.shutdown() }
    }
}

struct CompareView: View {
    var player: ComparePlayer

    var body: some View {
        VStack(spacing: 0) {
            if !player.request.aligned {
                Notice(symbol: "exclamationmark.triangle.fill", tint: Theme.warning,
                       text: "No alignment is recorded for these two files. Both start at 0:00 and run at their own speed.", lineLimit: 2)
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
            }
            HStack(spacing: 10) {
                ComparePaneView(pane: player.reference, isReference: true, waiting: nil)
                ComparePaneView(pane: player.member, isReference: false, waiting: waitingText)
            }
            .padding(12)
            Divider()
            CompareScrubber(map: player.map, time: player.referenceTime, letter: player.request.reference.letter) { player.seek(to: $0) }
                .padding(.horizontal, 16)
                .padding(.top, 10)
            controls
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
        // Space and the arrows act on the player whichever button has the focus.
        .keyCommands([
            KeyCommand(.space) { player.togglePlay() },
            KeyCommand(.left) { player.step(-5) },
            KeyCommand(.right) { player.step(5) },
            KeyCommand(.up) { player.jumpToPreviousMarker() },
            KeyCommand(.down) { player.jumpToNextMarker() },
        ])
    }

    private var waitingText: String? {
        switch player.memberPosition {
        case .playing: return nil
        case .waiting(_, let resumeAt):
            return "This part is not in \(player.request.member.letter). It goes on at \(Fmt.duration(resumeAt)) in \(player.request.reference.letter)."
        case .ended:
            return "\(player.request.member.letter) has nothing more that matches."
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Button {
                player.jumpToPreviousMarker()
            } label: {
                Image(systemName: "backward.end.fill")
            }
            .keyboardShortcut(.upArrow, modifiers: [])
            .help("The previous sampled frame (↑)")
            .accessibilityLabel("Previous sampled frame")
            Button {
                player.step(-5)
            } label: {
                Image(systemName: "gobackward.5")
            }
            .keyboardShortcut(.leftArrow, modifiers: [])
            .help("Back 5 seconds (←)")
            .accessibilityLabel("Back 5 seconds")
            Button {
                player.togglePlay()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 22)
            }
            .keyboardShortcut(.space, modifiers: [])
            .controlSize(.large)
            .disabled(player.reference.state != .ready)
            .help(player.isPlaying ? "Pause (Space)" : "Play (Space)")
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            Button {
                player.step(5)
            } label: {
                Image(systemName: "goforward.5")
            }
            .keyboardShortcut(.rightArrow, modifiers: [])
            .help("Forward 5 seconds (→)")
            .accessibilityLabel("Forward 5 seconds")
            Button {
                player.jumpToNextMarker()
            } label: {
                Image(systemName: "forward.end.fill")
            }
            .keyboardShortcut(.downArrow, modifiers: [])
            .help("The next sampled frame (↓)")
            .accessibilityLabel("Next sampled frame")
            Spacer(minLength: 12)
            Text("Space plays and pauses  ·  ← → step 5 s  ·  ↑ ↓ jump between the sampled frames")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }
}

// MARK: - A pane

private struct ComparePaneView: View {
    var pane: ComparePane
    var isReference: Bool
    /// Why this pane stands still although playback runs; nil when it does not.
    var waiting: String?

    @State private var poster: ThumbnailStore.Request?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                LetterTag(letter: pane.side.letter, isReference: isReference)
                Text(pane.side.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(pane.side.path)
                if pane.isPreview {
                    Chip(text: "Preview", symbol: "wand.and.stars", tint: Theme.warning, prominent: true)
                        .help("This file cannot be played directly. A preview at reduced size, made by ffmpeg, plays in its place.")
                }
                Spacer(minLength: 6)
                Button {
                    pane.muted.toggle()
                } label: {
                    Image(systemName: pane.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 18)
                }
                .buttonStyle(.borderless)
                .help(pane.muted ? "Sound is off for this file" : "Sound is on for this file")
                .accessibilityLabel(pane.muted ? "Unmute" : "Mute")
            }
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.black)
                if !pane.hasPicture, let poster {
                    ThumbnailView(request: poster, cornerRadius: 0)
                        .opacity(0.9)
                }
                PlayerLayerView(player: pane.player) { pane.hasPicture = $0 }
                overlay
            }
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 6) {
                Text(Fmt.playerTime(pane.fileTime))
                    .font(.system(size: 13, weight: .semibold))
                    .monospacedDigit()
                Text("of \(Fmt.duration(pane.side.duration))")
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer()
                Text(isReference ? "sets the time" : "kept in step")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .task(id: pane.side.fileID) {
            // A stored keyframe stands in until the player has a picture of its own.
            guard let frames = await ThumbnailStore.shared.frameIndex(fileID: pane.side.fileID),
                  let hit = frames.nearestFrame(to: pane.fileTime, tolerance: .infinity) else { return }
            poster = .frame(fileID: pane.side.fileID, index: hit.index)
        }
    }

    @ViewBuilder
    private var overlay: some View {
        switch pane.state {
        case .loading:
            status("Opening", spinner: true)
        case .preparing:
            status("Making a preview with ffmpeg", spinner: true)
        case .failed(let message):
            status(message, symbol: "exclamationmark.triangle.fill")
        case .ready:
            if let waiting {
                status(waiting, symbol: "pause.circle")
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 10)
            }
        }
    }

    private func status(_ text: String, symbol: String? = nil, spinner: Bool = false) -> some View {
        HStack(spacing: 7) {
            if spinner { ProgressView().controlSize(.small) }
            if let symbol { Image(systemName: symbol).font(.system(size: 12, weight: .semibold)) }
            // A line limit, not a free-growing text: see Notice.
            Text(text)
                .font(.callout)
                .multilineTextAlignment(.leading)
                .lineLimit(4)
                .help(text)
        }
        .foregroundStyle(Color.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 20)
        .environment(\.colorScheme, .dark)
    }
}

/// The video itself: an AVPlayerLayer, without the system's own transport controls.
private struct PlayerLayerView: NSViewRepresentable {
    var player: AVPlayer
    var pictureChanged: (Bool) -> Void

    func makeNSView(context: Context) -> PlayerLayerHost {
        let view = PlayerLayerHost()
        view.attach(player, pictureChanged: pictureChanged)
        return view
    }

    func updateNSView(_ view: PlayerLayerHost, context: Context) {
        if view.playerLayer.player !== player { view.attach(player, pictureChanged: pictureChanged) }
    }

    static func dismantleNSView(_ view: PlayerLayerHost, coordinator: ()) {
        view.detach()
    }
}

private final class PlayerLayerHost: NSView {
    let playerLayer = AVPlayerLayer()
    private var observation: NSKeyValueObservation?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    func attach(_ player: AVPlayer, pictureChanged: @escaping (Bool) -> Void) {
        playerLayer.player = player
        observation = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { layer, _ in
            let ready = layer.isReadyForDisplay
            DispatchQueue.main.async { pictureChanged(ready) }
        }
    }

    func detach() {
        observation = nil
        playerLayer.player = nil
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}

// MARK: - Scrubber

/// The matched range in the reference file's time: the stretches both files share, the sampled
/// frames as numbered markers, and the position. Click or drag to move both files.
private struct CompareScrubber: View {
    var map: PlaybackMap
    var time: Double
    var letter: String
    var seek: (Double) -> Void

    private let trackHeight: CGFloat = 8
    private let markerSize: CGFloat = 15

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { proxy in
                let width = max(1, proxy.size.width)
                let length = max(map.length, 0.001)
                let x: (Double) -> CGFloat = { CGFloat(($0 - map.range.lowerBound) / length) * width }
                let trackY = markerSize + 5
                ZStack(alignment: .topLeading) {
                    Capsule().fill(Theme.track)
                        .frame(width: width, height: trackHeight)
                        .offset(y: trackY)
                    ForEach(Array(map.pieces.enumerated()), id: \.offset) { _, piece in
                        Capsule().fill(Color.accentColor.opacity(0.45))
                            .frame(width: max(2, x(piece.r1) - x(piece.r0)), height: trackHeight)
                            .offset(x: x(piece.r0), y: trackY)
                    }
                    Capsule().fill(Color.accentColor)
                        .frame(width: max(0, x(map.clamp(time))), height: trackHeight)
                        .offset(y: trackY)
                    ForEach(Array(map.markers.enumerated()), id: \.offset) { index, marker in
                        Button {
                            seek(marker)
                        } label: {
                            Text("\(index + 1)")
                                .font(.system(size: 9, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(Color.primary)
                                .frame(width: markerSize, height: markerSize)
                                .background(Color.primary.opacity(0.16), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Sampled frame \(index + 1): \(Fmt.duration(marker)) in \(letter)")
                        .offset(x: min(width - markerSize, max(0, x(marker) - markerSize / 2)), y: 0)
                    }
                    Circle()
                        .fill(Color.white)
                        .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 2))
                        .shadow(color: .black.opacity(0.25), radius: 1.5, y: 0.5)
                        .frame(width: 16, height: 16)
                        .offset(x: min(width - 16, max(0, x(map.clamp(time)) - 8)), y: trackY + trackHeight / 2 - 8)
                        .allowsHitTesting(false)
                }
                .frame(width: width, height: proxy.size.height, alignment: .topLeading)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            // The markers above the track are buttons of their own.
                            guard value.startLocation.y > markerSize + 1 else { return }
                            seek(map.range.lowerBound + Double(min(width, max(0, value.location.x)) / width) * map.length)
                        }
                )
            }
            .frame(height: markerSize + 5 + trackHeight + 6)
            HStack {
                Text(Fmt.duration(map.range.lowerBound))
                Spacer()
                Text("\(letter)  \(Fmt.playerTime(map.clamp(time)))")
                    .foregroundStyle(.primary)
                    .fontWeight(.medium)
                Spacer()
                Text(Fmt.duration(map.range.upperBound))
            }
            .font(.system(size: 11))
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
        .accessibilityElement()
        .accessibilityLabel("Position in \(letter)")
        .accessibilityValue(Fmt.duration(time))
    }
}
