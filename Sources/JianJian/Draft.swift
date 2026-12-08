import SwiftUI
import AVFoundation

enum Lane: String, Codable, CaseIterable {
    case title, sticker, subtitle, video, voice, music, effects
    var name: String {
        switch self {
        case .title: return "标题"
        case .sticker: return "贴纸"
        case .subtitle: return "字幕"
        case .video: return "视频"
        case .voice: return "人声"
        case .music: return "配乐"
        case .effects: return "音效"
        }
    }
    var color: Color {
        switch self {
        case .title: return .yellow
        case .sticker: return .orange
        case .subtitle: return .cyan
        case .video: return .mint
        case .voice: return .teal
        case .music: return .purple
        case .effects: return .pink
        }
    }
    var isText: Bool { self == .title || self == .subtitle }
    var isAudio: Bool { self == .voice || self == .music || self == .effects }
}

struct TimelinePiece: Codable, Identifiable, Equatable {
    var id: UUID
    let kind: Lane
    var start: Double
    var end: Double
    var text: String
    var source: Double
    var volume: Double
    let group: Int
    var length: Double { end - start }
}

@MainActor final class EditDraft: ObservableObject, Identifiable {
    let folder: URL
    let source: URL
    let filename: String
    let duration: Double
    let player = AVPlayer()
    @Published var pieces: [TimelinePiece]
    @Published var selected: UUID?
    @Published var position = 0.0
    @Published var playing = false
    @Published var failure: String?
    @Published var history: [[TimelinePiece]] = []
    @Published var waveform = Waveform.loading
    @Published var stickers: [Int: NSImage] = [:]
    @Published var frames: [NSImage] = []
    private var observer: Any?
    private var rebuild: Task<Void, Never>?
    var active: TimelinePiece? { pieces.first { $0.id == selected } }
    var end: Double { pieces.map(\.end).max() ?? 0 }

    init(folder: URL, source: URL, filename: String) throws {
        self.folder = folder
        self.source = source
        self.filename = filename
        let data = try Data(contentsOf: folder.appendingPathComponent("tracks.json"))
        let tracks = try JSONDecoder().decode([TimelinePiece].self, from: data)
        duration = tracks.map(\.end).max() ?? 0
        pieces = tracks
        selected = tracks.first?.id
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, time.seconds.isFinite else { return }
                if self.playing { self.position = time.seconds }
                if self.player.timeControlStatus == .paused { self.playing = false }
            }
        }
        refresh()
    }

    deinit {
        rebuild?.cancel()
        if let observer { player.removeTimeObserver(observer) }
        try? FileManager.default.removeItem(at: folder)
    }

    func loadMedia() async {
        guard frames.isEmpty else { return }
        for piece in pieces where piece.kind == .sticker {
            stickers[piece.group] = NSImage(contentsOf: folder.appendingPathComponent("sticker-\(piece.group).png"))
        }
        let url = folder.appendingPathComponent("base.mp4")
        waveform = (try? await Waveform.read(url: url, duration: duration)) ?? .unavailable
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.maximumSize = CGSize(width: 144, height: 81)
        for i in 0..<24 {
            guard !Task.isCancelled else { return }
            let time = CMTime(seconds: duration * Double(i) / 24, preferredTimescale: 600)
            if let frame = try? await generator.image(at: time) {
                frames.append(NSImage(cgImage: frame.image, size: .zero))
            }
        }
    }

    func seek(_ time: Double) {
        player.pause()
        playing = false
        position = max(0, min(time, end))
        player.seek(to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func toggle() {
        if playing { seek(position); return }
        if position >= end - 0.04 { seek(0) }
        player.play()
        playing = true
    }

    func select(_ piece: TimelinePiece) {
        selected = piece.id
        if position < piece.start || position >= piece.end { seek(piece.start) }
    }

    func checkpoint() {
        if history.last != pieces { history.append(pieces) }
        if history.count > 60 { history.removeFirst() }
    }

    func undo() {
        guard let previous = history.popLast() else { return }
        pieces = previous
        if active == nil { selected = pieces.first?.id }
        refresh()
    }

    func replace(_ piece: TimelinePiece) {
        guard let i = pieces.firstIndex(where: { $0.id == piece.id }) else { return }
        pieces[i] = piece
    }

    func split() {
        guard var piece = active, position > piece.start + 0.05, position < piece.end - 0.05 else { return }
        checkpoint()
        var right = piece
        right.id = UUID()
        right.start = position
        right.source += position - piece.start
        piece.end = position
        replace(piece)
        pieces.append(right)
        selected = right.id
        refresh()
    }

    func remove() {
        guard let piece = active else { return }
        guard piece.kind != .video || pieces.filter({ $0.kind == .video }).count > 1 else {
            failure = "请至少保留一段视频。"
            return
        }
        checkpoint()
        pieces.removeAll { $0.id == piece.id }
        selected = nil
        refresh()
    }

    func rippleDelete() {
        guard let cut = active, cut.kind == .video,
              pieces.contains(where: { $0.kind == .video && $0.id != cut.id }) else { return }
        checkpoint()
        var kept: [TimelinePiece] = []
        for piece in pieces {
            if piece.start < cut.start {
                var left = piece
                left.end = min(piece.end, cut.start)
                if left.length > 0.001 { kept.append(left) }
            }
            if piece.end > cut.end {
                var right = piece
                if piece.start < cut.start { right.id = UUID() }
                right.source += max(0, cut.end - piece.start)
                right.start = max(cut.end, piece.start) - cut.length
                right.end -= cut.length
                if right.length > 0.001 { kept.append(right) }
            }
        }
        pieces = kept
        selected = nil
        position = min(end, cut.start)
        refresh()
    }

    func refresh() {
        rebuild?.cancel()
        seek(position)
        let snapshot = pieces
        rebuild = Task {
            do {
                let composition = AVMutableComposition()
                let mix = AVMutableAudioMix()
                var parameters: [AVAudioMixInputParameters] = []
                let base = AVURLAsset(url: folder.appendingPathComponent("base.mp4"))
                let music = AVURLAsset(url: folder.appendingPathComponent("music.wav"))
                let effects = AVURLAsset(url: folder.appendingPathComponent("effects.wav"))
                for lane in [Lane.video, .voice, .music, .effects] {
                    let media: AVMediaType = lane == .video ? .video : .audio
                    let asset = lane == .music ? music : (lane == .effects ? effects : base)
                    guard let input = try await asset.loadTracks(withMediaType: media).first,
                          let track = composition.addMutableTrack(withMediaType: media, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
                    let available = try await input.load(.timeRange).end.seconds
                    let volume = AVMutableAudioMixInputParameters(track: track)
                    for piece in snapshot.filter({ $0.kind == lane }).sorted(by: { $0.start < $1.start }) {
                        let length = min(available - piece.source, piece.length)
                        guard length > 0 else { continue }
                        let at = CMTime(seconds: piece.start, preferredTimescale: 60000)
                        let range = CMTimeRange(start: CMTime(seconds: piece.source, preferredTimescale: 60000),
                                                duration: CMTime(seconds: length, preferredTimescale: 60000))
                        try track.insertTimeRange(range, of: input, at: at)
                        if lane.isAudio { volume.setVolume(Float(piece.volume), at: at) }
                    }
                    if lane.isAudio { parameters.append(volume) }
                }
                try Task.checkCancellation()
                if composition.duration.seconds < end {
                    composition.insertEmptyTimeRange(CMTimeRange(start: composition.duration, end: CMTime(seconds: end, preferredTimescale: 60000)))
                }
                mix.inputParameters = parameters
                let item = AVPlayerItem(asset: composition)
                item.audioMix = mix
                player.replaceCurrentItem(with: item)
                seek(position)
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}
