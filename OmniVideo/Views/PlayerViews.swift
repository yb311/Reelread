import AVFoundation
import Observation
import SwiftUI

@MainActor @Observable
final class PlayerController {
    let player = AVPlayer()
    private(set) var time: Double = 0
    private(set) var duration: Double = 0
    private(set) var isPlaying = false
    private(set) var url: URL?
    var hasMedia: Bool { url != nil }
    var rate: Float = 1 { didSet { player.defaultRate = rate; if isPlaying { player.rate = rate } } }
    var volume: Float = 1 { didSet { player.volume = volume; if volume > 0 { audible = volume } } }
    /// Where muting returns to.
    @ObservationIgnored private var audible: Float = 1
    func toggleMute() { volume = volume > 0 ? 0 : audible }

    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var isSeeking = false
    @ObservationIgnored private var nextSeek: Double?

    func load(_ url: URL?, duration: Double, at start: Double) {
        self.duration = duration
        time = start
        self.url = url
        guard let url else { return }
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
        player.actionAtItemEnd = .pause
        if start > 0 { seek(start) }
        guard observer == nil else { return }
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.isSeeking, time.seconds.isFinite else { return }
                self.time = time.seconds
            }
        }
        statusObservation = player.observe(\.timeControlStatus) { [weak self] player, _ in
            let playing = player.timeControlStatus != .paused
            Task { @MainActor in self?.isPlaying = playing }
        }
    }

    func close() {
        player.pause()
        if let observer { player.removeTimeObserver(observer) }
        observer = nil
        statusObservation = nil
        player.replaceCurrentItem(with: nil)
    }

    func toggle() {
        guard hasMedia else { return }
        if isPlaying { player.pause() } else {
            if duration > 0, time >= duration - 0.2 { seek(0) }
            player.playImmediately(atRate: rate)
        }
    }

    /// While dragging, only the newest position is sought to, so scrubbing stays smooth.
    func seek(_ target: Double) {
        let target = min(max(0, target), duration > 0 ? duration : .greatestFiniteMagnitude)
        time = target
        guard hasMedia else { return }
        if isSeeking { nextSeek = target; return }
        isSeeking = true
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isSeeking = false
                if let next = self.nextSeek { self.nextSeek = nil; self.seek(next) }
            }
        }
    }
}

struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer

    final class View: NSView {
        let playerLayer = AVPlayerLayer()
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer = CALayer()
            layer?.addSublayer(playerLayer)
            playerLayer.videoGravity = .resizeAspect
        }
        required init?(coder: NSCoder) { fatalError() }
        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }
    }

    func makeNSView(context: Context) -> View {
        let view = View()
        view.playerLayer.player = player
        return view
    }
    func updateNSView(_ view: View, context: Context) { view.playerLayer.player = player }
}

/// Subtitles drawn over the picture.
struct CaptionOverlay: View {
    let player: PlayerController
    let document: VideoDocument
    @Environment(AppSettings.self) private var settings

    var body: some View {
        if settings.showCaptions, let line = Subtitles.line(at: player.time, in: document.lines) {
            VStack(spacing: 4) {
                switch settings.captionContent {
                case .both where !line.translation.isEmpty:
                    // The translation leads, because it is what most people read.
                    Text(line.translation).font(.system(size: settings.captionSize, weight: .medium))
                    Text(line.text).font(.system(size: settings.captionSize * 0.78)).opacity(0.85)
                default: Text(settings.captionContent.text(line)).font(.system(size: settings.captionSize, weight: .medium))
                }
            }
                .foregroundStyle(.white)
                .multilineTextAlignment(.center).lineSpacing(3)
                .padding(.horizontal, 14).padding(.vertical, 6)
                .background(Color(white: 0.04).opacity(0.74), in: .rect(cornerRadius: 6))
                .padding(.horizontal, 24).padding(.bottom, 18)
        }
    }
}

struct TransportBar: View {
    let player: PlayerController
    let document: VideoDocument
    let captureFrame: (() -> Void)?
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var player = player
        @Bindable var settings = settings
        HStack(spacing: 4) {
            PlayButton(player: player).padding(.trailing, 6)
            IconButton(symbol: "gobackward.5", title: L("后退 5 秒（←）"), size: 16) { player.seek(player.time - 5) }
            IconButton(symbol: "goforward.5", title: L("前进 5 秒（→）"), size: 16) { player.seek(player.time + 5) }
            HStack(spacing: 4) {
                Text(Timecode.string(player.time)).foregroundStyle(Theme.signal)
                Text("/ \(Timecode.string(player.duration))").foregroundStyle(Theme.muted)
            }
            .font(.system(size: 13, weight: .medium, design: .monospaced)).padding(.leading, 6).lineLimit(1).fixedSize()
            Spacer(minLength: 6)
            // Icons alone are hard to guess, so they are named wherever there is room.
            ViewThatFits(in: .horizontal) {
                options(named: true)
                options(named: false)
            }
            Menu {
                Picker(L("速度"), selection: $player.rate) {
                    ForEach([0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 3] as [Float], id: \.self) { Text("\(Self.name($0))×").tag($0) }
                }
                .pickerStyle(.inline)
            } label: { Text("\(Self.name(player.rate))×").monospacedDigit() }
                .flatMenu().id(player.rate).help(L("播放速度"))
            VolumeButton(player: player)
        }
        .disabled(!player.hasMedia)
    }

    private func options(named: Bool) -> some View {
        HStack(spacing: 4) {
            if let captureFrame { IconButton(symbol: "camera.viewfinder", title: L("把当前画面放进笔记"), label: named ? L("截图到笔记") : nil) { captureFrame() } }
            if !document.lines.isEmpty {
                IconButton(symbol: settings.showCaptions ? "captions.bubble.fill" : "captions.bubble", title: settings.showCaptions ? L("隐藏字幕（C）") : L("显示字幕（C）"),
                           label: named ? L("字幕") : nil, isOn: settings.showCaptions) { settings.showCaptions.toggle() }
            }
        }
    }

    private static func name(_ rate: Float) -> String { rate.formatted(.number.precision(.fractionLength(0...2))) }
}

/// The one round button, so that it is found without looking.
private struct PlayButton: View {
    let player: PlayerController
    @State private var hovering = false

    var body: some View {
        let title = player.isPlaying ? L("暂停（空格）") : L("播放（空格）")
        Button { player.toggle() } label: {
            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 18, weight: .medium)).foregroundStyle(Theme.onInk)
                .frame(width: 46, height: 46).background(Theme.ink, in: .circle).opacity(hovering ? 0.84 : 1).contentShape(.circle)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(title).accessibilityLabel(title)
    }
}

/// A click mutes; the level is above it as long as the pointer is at either of them.
private struct VolumeButton: View {
    @Bindable var player: PlayerController
    @State private var isOpen = false
    @State private var isHovering = false
    @State private var isDragging = false

    var body: some View {
        IconButton(symbol: player.volume == 0 ? "speaker.slash" : player.volume < 0.5 ? "speaker.wave.1" : "speaker.wave.2", title: player.volume == 0 ? L("取消静音") : L("静音")) { player.toggleMute() }
            .overlay(alignment: .top) {
                Color.clear.frame(height: 0).overlay(alignment: .bottomTrailing) {
                    if isOpen {
                        Slider(value: $player.volume, in: 0...1) { isDragging = $0 }.tint(Theme.ink).frame(width: 120).accessibilityLabel(L("音量"))
                            .padding(.horizontal, 14).frame(height: 38).floating(radius: 10)
                            // The way from the button to the level belongs to it as well.
                            .padding(.bottom, 6).contentShape(.rect)
                    }
                }
            }
            .onHover { isHovering = $0; if $0 { isOpen = true } }
            // A pointer that takes a short cut past the corner still arrives.
            .task(id: isHovering || isDragging) {
                guard !isHovering, !isDragging else { return }
                try? await Task.sleep(for: .milliseconds(300))
                if !Task.isCancelled { isOpen = false }
            }
    }
}

/// Pictures taken from the video itself at any moment, for the timeline.
@MainActor @Observable
final class StripPictures {
    private(set) var tiles: [Int: CGImage] = [:]
    private(set) var preview: CGImage?

    private static func generator(_ url: URL, pixels: CGFloat, tolerance: Double) -> AVAssetImageGenerator {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: pixels, height: pixels)
        generator.requestedTimeToleranceBefore = CMTime(seconds: tolerance, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: tolerance, preferredTimescale: 600)
        return generator
    }

    func load(_ url: URL, count: Int, duration: Double) async {
        let length = duration / Double(count)
        let times = (0..<count).map { CMTime(seconds: (Double($0) + 0.5) * length, preferredTimescale: 600) }
        var loaded: [Int: CGImage] = [:]
        for await result in Self.generator(url, pixels: 260, tolerance: min(1, length / 4)).images(for: times) {
            guard !Task.isCancelled else { return }
            if case .success(let requested, let image, _) = result { loaded[Int(requested.seconds / length)] = image }
        }
        tiles = loaded
    }

    func show(_ url: URL, at time: Double) async {
        // Skips the positions the pointer only passes over.
        try? await Task.sleep(for: .milliseconds(40))
        guard !Task.isCancelled else { return }
        let image = try? await Self.generator(url, pixels: 400, tolerance: 0.1).image(at: CMTime(seconds: time, preferredTimescale: 600)).image
        if let image, !Task.isCancelled { preview = image }
    }
}

/// The video laid out as a strip of what it shows at each point. Drag to scrub, hover to preview.
struct FilmTimeline: View {
    let player: PlayerController
    let document: VideoDocument
    let itemID: String
    let activeSection: String?
    @Environment(Library.self) private var library
    @State private var hover: Double?
    @State private var pictures = StripPictures()

    private static let height: CGFloat = 50, names: CGFloat = 23, band: CGFloat = 10

    /// A part of the notes on the timeline. Without any, the whole video is one.
    private struct Chapter: Identifiable { var id: String, title: String, start: Double, end: Double }

    private var chapters: [Chapter] {
        guard player.duration > 0 else { return [] }
        let whole = Chapter(id: "", title: "", start: 0, end: player.duration)
        var list: [Chapter] = []
        for section in (document.note?.sections ?? []).sorted(by: { $0.start < $1.start }) where section.start < player.duration {
            // Several that begin together are only shown once.
            if let last = list.last, section.start - last.start < player.duration / 400 { continue }
            if !list.isEmpty { list[list.count - 1].end = section.start }
            list.append(Chapter(id: section.id, title: section.title, start: list.isEmpty ? 0 : section.start, end: player.duration))
        }
        return list.count > 1 ? list : [whole]
    }

    var body: some View {
        let chapters = chapters, hasNames = chapters.count > 1, hasBand = hasBand
        let active = document.note?.sections.first { $0.id == activeSection }.flatMap { section in chapters.last { $0.start <= section.start } }?.id ?? chapters.first?.id
        GeometryReader { proxy in
            let width = proxy.size.width
            VStack(alignment: .leading, spacing: 0) {
                if hasNames { titles(chapters, active, width).frame(width: width, height: Self.names, alignment: .topLeading) }
                VStack(spacing: Self.band - 4) {
                    strip(width)
                        .frame(width: width, height: Self.height)
                        .mask(alignment: .leading) {
                            ZStack(alignment: .leading) {
                                ForEach(chapters) { chapter in
                                    RoundedRectangle(cornerRadius: 6).opacity(chapter.id == active ? 1 : 0.5)
                                        .frame(width: max(1, place(chapter.end, width) - place(chapter.start, width) - (chapter.id == chapters.last?.id ? 0 : gap(chapters)))).offset(x: place(chapter.start, width))
                                }
                            }
                            .frame(width: width, alignment: .leading)
                        }
                        .overlay(alignment: .topLeading) { Playhead(player: player, width: width, height: Self.height + 10).offset(y: -5) }
                    if hasBand { speakerBand }
                }
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    hover = nil
                    player.seek(value.location.x / width * player.duration)
                })
                .onContinuousHover { phase in
                    if case .active(let point) = phase { hover = min(max(0, point.x / width), 1) * player.duration } else { hover = nil }
                }
            }
            // Above the names and in front of everything, so that it hides nothing of the timeline.
            .overlay(alignment: .top) {
                Color.clear.frame(height: 0).overlay(alignment: .bottomLeading) { if let hover, player.duration > 0 { preview(hover, width).padding(.bottom, 8) } }
            }
        }
        .frame(height: Self.height + (hasNames ? Self.names : 0) + (hasBand ? Self.band : 0))
        .accessibilityElement()
        .accessibilityLabel(L("时间轴"))
        .accessibilityValue(Timecode.string(player.time))
        .accessibilityAdjustableAction { player.seek(player.time + ($0 == .increment ? 10 : -10)) }
    }

    private func place(_ time: Double, _ width: CGFloat) -> CGFloat { time / player.duration * width }
    private func gap(_ chapters: [Chapter]) -> CGFloat { chapters.count > 20 ? 2 : 4 }

    /// Names where they fit. A click goes to where the part begins.
    private func titles(_ chapters: [Chapter], _ active: String?, _ width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(chapters) { chapter in
                let room = place(chapter.end, width) - place(chapter.start, width) - 10
                if room > 38 {
                    Button { player.seek(chapter.start) } label: {
                        Text(chapter.title).font(.system(size: 12, weight: chapter.id == active ? .semibold : .medium)).foregroundStyle(chapter.id == active ? Theme.ink : Theme.muted)
                            .lineLimit(1).frame(width: room, height: 16, alignment: .leading).contentShape(.rect)
                    }
                    .buttonStyle(.plain).help(chapter.title).offset(x: place(chapter.start, width) + 1)
                }
            }
        }
    }

    private var video: URL? { library.item(itemID)?.hasVideo == true ? player.url : nil }

    @ViewBuilder private func strip(_ width: CGFloat) -> some View {
        let count = max(1, Int(width / (Self.height * 16 / 9)))
        if let video {
            HStack(spacing: 0) {
                ForEach(0..<count, id: \.self) { slot in
                    Theme.raised.overlay { if let image = pictures.tiles[slot] { Image(decorative: image, scale: 1).resizable().scaledToFill() } }.clipped()
                }
            }
            .task(id: "\(count) \(player.duration)") { if player.duration > 0 { await pictures.load(video, count: count, duration: player.duration) } }
        } else if document.frames.isEmpty {
            Theme.raised
        } else {
            // The file is missing, so the stills have to do.
            HStack(spacing: 0) {
                ForEach(0..<count, id: \.self) { slot in
                    let frame = document.frame(near: (Double(slot) + 0.5) / Double(count) * player.duration)!
                    Color.clear.overlay { StillImage(url: library.frameURL(frame, of: itemID), pixels: 200) }.clipped()
                }
            }
        }
    }

    /// Who speaks when matters in a conversation, not where one person explains and others are only quoted.
    private var hasBand: Bool { document.speakers.count > 1 && library.item(itemID)?.kind == .conversation }

    /// One piece for everything a person says until somebody else speaks.
    private var turns: [(speaker: String, start: Double, end: Double)] {
        document.lines.reduce(into: []) { turns, line in
            if turns.last?.speaker == line.speaker { turns[turns.count - 1].end = line.end } else { turns.append((line.speaker, line.start, line.end)) }
        }
    }

    private var speakerBand: some View {
        let speakers = document.speakers
        return Canvas { context, size in
            guard player.duration > 0 else { return }
            for turn in turns {
                let x = turn.start / player.duration * size.width
                let color = Theme.speakers[(speakers.firstIndex(of: turn.speaker) ?? 0) % Theme.speakers.count]
                context.fill(Path(CGRect(x: x, y: 0, width: max(1, (turn.end - turn.start) / player.duration * size.width - 1), height: size.height)), with: .color(color))
            }
        }
        .frame(height: 4).clipShape(.rect(cornerRadius: 2))
    }

    private func preview(_ time: Double, _ width: CGFloat) -> some View {
        let cardWidth: CGFloat = 168
        let x = min(max(0, time / player.duration * width - cardWidth / 2), max(0, width - cardWidth))
        let section = document.note?.sections.last { $0.start <= time }
        return VStack(alignment: .leading, spacing: 5) {
            if let video {
                Theme.raised.overlay { if let image = pictures.preview { Image(decorative: image, scale: 1).resizable().scaledToFill() } }
                    .frame(width: cardWidth - 12, height: (cardWidth - 12) * 9 / 16).clipShape(.rect(cornerRadius: 4))
                    .task(id: time) { await pictures.show(video, at: time) }
            } else if let frame = document.frame(near: time) {
                StillImage(url: library.frameURL(frame, of: itemID), pixels: 400).frame(width: cardWidth - 12, height: (cardWidth - 12) * 9 / 16).clipShape(.rect(cornerRadius: 4))
            }
            HStack(spacing: 6) {
                Text(Timecode.string(time)).font(.timecode).foregroundStyle(Theme.signal)
                if hasBand, let speaker = turns.last(where: { $0.start <= time })?.speaker, !speaker.isEmpty {
                    Circle().fill(Theme.speakers[(document.speakers.firstIndex(of: speaker) ?? 0) % Theme.speakers.count]).frame(width: 7, height: 7)
                    Text(speaker).font(.system(size: 11.5)).foregroundStyle(Theme.muted).lineLimit(1)
                }
            }
            if let section { Text(section.title).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.ink).lineLimit(2) }
        }
        .padding(6).frame(width: cardWidth, alignment: .leading)
        .floating(radius: 10)
        .offset(x: x).allowsHitTesting(false)
    }
}

private struct Playhead: View {
    let player: PlayerController
    let width: CGFloat
    let height: CGFloat
    var body: some View {
        let x = player.duration > 0 ? player.time / player.duration * width : 0
        Capsule().fill(Theme.signal).frame(width: 3, height: height)
            .background { Capsule().fill(Theme.canvas).padding(-2) }
            .offset(x: min(max(0, x - 1.5), width - 3)).allowsHitTesting(false)
    }
}
