import ClipCore
import AppKit
import AVKit
import SwiftUI
import UniformTypeIdentifiers

struct Source: Identifiable {
    let url: URL
    let duration: Double
    var thumbnail: NSImage?
    var speakerName: String?
    var displayName: String {
        let name = speakerName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !name.isEmpty { return name }
        let filename = url.deletingPathExtension().lastPathComponent
        if filename.hasPrefix("梦幻老王") { return "老王" }
        return filename.contains("旭旭宝宝") || filename.contains("宝哥") ? "宝哥" : "主播"
    }
    var discussionRevision: String?
    var discussion: [DiscussionClip]?
    var transcript: [DiscussionClip.Caption]?
    var waveform: Waveform = .loading
    var range: ClipRange
    var id: URL { url }
}

func stamp(_ seconds: Double) -> String {
    let n = Int(max(0, seconds) * 100)
    return String(format: "%02d:%02d.%02d", n / 6000, n / 100 % 60, n % 100)
}

@MainActor final class Editor: ObservableObject {
    @Published var sources: [Source] = []
    @Published var current: URL?
    @Published var position = 0.0
    @Published var playing = false
    @Published var importing = false
    @Published var exporting = false
    @Published var progress = 0.0
    @Published var error: String?
    @Published var result: URL?
    enum TextPreview { case original, title, subtitle }
    @Published var titleLayout = TextLayout.load("titleLayout") {
        didSet { titleLayout.save("titleLayout") }
    }
    @Published var subtitleLayout = TextLayout.load("subtitleLayout") {
        didSet { subtitleLayout.save("subtitleLayout") }
    }
    @Published var textPreview = TextPreview.title
    @Published var previewID: UUID?
    var previewItem: DiscussionClip? {
        guard let items = clip?.discussion else { return nil }
        return items.first { $0.id == previewID && $0.feedback != -1 } ?? items.first { $0.feedback != -1 }
    }
    @Published var draft: EditDraft?
    @Published var finishedPreview: FinishedPreview?
    @Published var analysisURL: URL?
    @Published var analysisStatus = ""
    var analysisProcess: Process?
    var joiningSession: AVAssetExportSession?
    var analysisTask: Task<Void, Never>?
    let player = AVPlayer()
    var observer: Any?
    var boundary: Any?
    var session: AVAssetExportSession?
    var index: Int? { sources.firstIndex { $0.url == current } }
    var clip: Source? { index.map { sources[$0] } }
    init() {
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, self.current != nil, time.seconds.isFinite else { return }
                self.position = time.seconds
                self.playing = self.player.rate != 0
            }
        }
        #if DEBUG
        enableDevelopmentReload()
        #endif
    }
    func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie]
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { ingest(panel.urls) }
    }
    func ingest(_ urls: [URL], onCompletion: (() -> Void)? = nil) {
        guard !importing, !exporting else { return }
        importing = true
        Task {
            defer { importing = false; onCompletion?() }
            var failures = [String]()
            for url in urls {
                if sources.contains(where: { $0.url == url }) { select(url); continue }
                do {
                    let asset = AVURLAsset(url: url)
                    let d = try await asset.load(.duration).seconds
                    guard d.isFinite, d > 0, try await asset.load(.isPlayable),
                          try await !asset.loadTracks(withMediaType: .video).isEmpty else { throw MediaError.invalid }
                    let generator = AVAssetImageGenerator(asset: asset)
                    generator.appliesPreferredTrackTransform = true
                    generator.maximumSize = CGSize(width: 240, height: 150)
                    let frame = try? await generator.image(at: .zero)
                    let image = frame.map { NSImage(cgImage: $0.image, size: .zero) }
                    sources.append(Source(url: url, duration: d, thumbnail: image, range: ClipRange(start: 0, end: d)))
                    select(url)
                } catch { failures.append(url.lastPathComponent + " · " + error.localizedDescription) }
            }
            if !failures.isEmpty { error = failures.joined(separator: "\n") }
        }
    }
    func pause() {
        player.pause()
        playing = false
        if let boundary { player.removeTimeObserver(boundary); self.boundary = nil }
    }
    func removeSource(_ url: URL) {
        guard !importing, !exporting,
              let removed = sources.firstIndex(where: { $0.url == url }) else { return }
        if analysisURL == url { cancelAnalysis() }
        sources.remove(at: removed)
        guard current == url else { return }
        if sources.isEmpty {
            pause()
            player.replaceCurrentItem(with: nil)
            current = nil
            result = nil
            position = 0
        } else {
            select(sources[min(removed, sources.count - 1)].url)
        }
    }

    func select(_ url: URL) {
        pause()
        current = url
        result = nil
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
        seek(clip?.range.start ?? 0)
    }
    func seek(_ value: Double) {
        pause()
        position = min(max(0, value), clip?.duration ?? 0)
        player.seek(to: CMTime(seconds: position, preferredTimescale: 60000), toleranceBefore: .zero, toleranceAfter: .zero)
    }
    func toggle(remaining: ArraySlice<ClipRange> = [], audition: ClipRange? = nil) {
        guard let clip else { return }
        if playing { pause(); return }
        let range = audition ?? clip.range
        if position < range.start || position >= range.end - 0.015 { seek(range.start) }
        if let boundary { player.removeTimeObserver(boundary); self.boundary = nil }
        let end = range.timeRange.end
        boundary = player.addBoundaryTimeObserver(forTimes: [NSValue(time: end)], queue: .main) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.playing, self.current == clip.url, let i = self.index else { return }
                self.pause()
                if let next = remaining.first {
                    self.sources[i].range = next
                    self.seek(next.start)
                    self.toggle(remaining: remaining.dropFirst())
                }
            }
        }
        player.play()
        playing = true
    }
    func mark(_ start: Bool) {
        guard let i = index else { return }
        let p = max(0, min(position, sources[i].duration))
        let r = sources[i].range
        guard start ? p < r.end : p > r.start else { error = "入点需要早于出点。"; return }
        pause()
        sources[i].range = start ? ClipRange(start: p, end: r.end) : ClipRange(start: r.start, end: p)
        result = nil
    }
    func save(discussion: DiscussionClip? = nil) {
        guard let clip, !exporting else { return }
        let ranges = discussion?.ranges ?? [clip.range]
        let suffix = discussion.map { "-讨论片段-" + stamp($0.start).replacingOccurrences(of: ":", with: "-") } ?? "-片段"
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = clip.url.deletingPathExtension().lastPathComponent + suffix + ".mp4"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        pause()
        exporting = true
        result = nil
        progress = 0
        Task {
            let monitor = Task {
                while !Task.isCancelled {
                    progress = Double(session?.progress ?? 0)
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            }
            defer { monitor.cancel(); session = nil; exporting = false }
            do {
                try await exportClip(source: clip.url, ranges: ranges, destination: url) { self.session = $0 }
                result = url
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }
}
