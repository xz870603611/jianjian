import AVFoundation
import Foundation

struct ClipRange {
    var start: Double
    var end: Double
    var timeRange: CMTimeRange {
        CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 60000),
                    end: CMTime(seconds: end, preferredTimescale: 60000))
    }
}

enum MediaError: LocalizedError {
    case invalid, unsupported, sameFile, failed
    var errorDescription: String? {
        switch self {
        case .invalid: return "请选择含有可播放画面的视频。"
        case .unsupported: return "此视频无法编码为 MP4。"
        case .sameFile: return "请选择其他文件名，保留原视频。"
        case .failed: return "导出未完成，请检查可用空间后重试。"
        }
    }
}

func exportClip(source: URL, range: ClipRange, destination: URL,
                onSession: (AVAssetExportSession) -> Void) async throws {
    guard source.resolvingSymlinksInPath().standardizedFileURL != destination.resolvingSymlinksInPath().standardizedFileURL else { throw MediaError.sameFile }
    let asset = AVURLAsset(url: source)
    let duration = try await asset.load(.duration).seconds
    guard range.start >= 0, range.end <= duration, range.end > range.start else { throw MediaError.invalid }
    guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality),
          session.supportedFileTypes.contains(.mp4) else { throw MediaError.unsupported }
    let fm = FileManager.default
    let temporary = destination.deletingLastPathComponent().appendingPathComponent(".jianjian-" + UUID().uuidString + ".mp4")
    defer { try? fm.removeItem(at: temporary) }
    session.outputURL = temporary
    session.outputFileType = .mp4
    session.timeRange = range.timeRange
    session.shouldOptimizeForNetworkUse = true
    onSession(session)
    await session.export()
    if session.status == .cancelled { throw CancellationError() }
    guard session.status == .completed else { throw session.error ?? MediaError.failed }
    if fm.fileExists(atPath: destination.path) {
        _ = try fm.replaceItemAt(destination, withItemAt: temporary)
    } else {
        try fm.moveItem(at: temporary, to: destination)
    }
}
