import AVFoundation
import Foundation

package struct ClipRange {
    package init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }
    package var start: Double
    package var end: Double
    package var timeRange: CMTimeRange {
        CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 60000),
                    end: CMTime(seconds: end, preferredTimescale: 60000))
    }
}

package enum MediaError: LocalizedError {
    case invalid, unsupported, sameFile, failed
    package var errorDescription: String? {
        switch self {
        case .invalid: return "请选择含有可播放画面的视频。"
        case .unsupported: return "此视频无法编码为 MP4。"
        case .sameFile: return "请选择其他文件名，保留原视频。"
        case .failed: return "导出未完成，请检查可用空间后重试。"
        }
    }
}

package func exportClip(source: URL, range: ClipRange, destination: URL, replaceExisting: Bool = true,
                onSession: (AVAssetExportSession) -> Void) async throws {
    try await exportClip(source: source, ranges: [range], destination: destination,
                         replaceExisting: replaceExisting, onSession: onSession)
}

package func exportClip(source: URL, ranges: [ClipRange], destination: URL, replaceExisting: Bool = true,
                        onSession: (AVAssetExportSession) -> Void) async throws {
    guard source.resolvingSymlinksInPath().standardizedFileURL != destination.resolvingSymlinksInPath().standardizedFileURL else { throw MediaError.sameFile }
    let asset = AVURLAsset(url: source)
    let duration = try await asset.load(.duration).seconds
    guard let first = ranges.first, ranges.allSatisfy({ $0.start >= 0 && $0.end <= duration && $0.end > $0.start })
    else { throw MediaError.invalid }
    let output: AVAsset
    if ranges.count > 1 {
        let composition = AVMutableComposition()
        for range in ranges {
            try await composition.insertTimeRange(range.timeRange, of: asset, at: composition.duration)
        }
        if let video = try await asset.loadTracks(withMediaType: .video).first {
            let transform = try await video.load(.preferredTransform)
            composition.tracks(withMediaType: .video).first?.preferredTransform = transform
        }
        output = composition
    } else {
        output = asset
    }
    guard let session = AVAssetExportSession(asset: output, presetName: AVAssetExportPresetHighestQuality),
          session.supportedFileTypes.contains(.mp4) else { throw MediaError.unsupported }
    let fm = FileManager.default
    let temporary = destination.deletingLastPathComponent().appendingPathComponent(".jianjian-" + UUID().uuidString + ".mp4")
    defer { try? fm.removeItem(at: temporary) }
    session.outputURL = temporary
    session.outputFileType = .mp4
    if ranges.count == 1 { session.timeRange = first.timeRange }
    session.shouldOptimizeForNetworkUse = true
    onSession(session)
    await session.export()
    if session.status == .cancelled { throw CancellationError() }
    guard session.status == .completed else { throw session.error ?? MediaError.failed }
    if replaceExisting && fm.fileExists(atPath: destination.path) {
        _ = try fm.replaceItemAt(destination, withItemAt: temporary)
    } else {
        try fm.moveItem(at: temporary, to: destination)
    }
}
