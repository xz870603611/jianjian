import AVFoundation
import SwiftUI

enum Waveform {
    case loading, noAudio, unavailable, samples([Float])

    static func read(url: URL, duration: Double) async throws -> Waveform {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return .noAudio }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        guard reader.canAdd(output) else { return .unavailable }
        reader.add(output)
        guard reader.startReading() else { return .unavailable }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var peaks = [Float](repeating: 0, count: 2048)
        var bytes = [Int16]()
        while let buffer = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            guard let format = CMSampleBufferGetFormatDescription(buffer),
                  let info = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  info.mSampleRate > 0, info.mChannelsPerFrame > 0 else { return .unavailable }
            let length = CMBlockBufferGetDataLength(block)
            let channels = Int(info.mChannelsPerFrame)
            let frameBytes = channels * 2
            guard length > 0, length % frameBytes == 0 else { continue }
            if bytes.count < length / 2 { bytes = Array(repeating: 0, count: length / 2) }
            let status = bytes.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
            }
            guard status == noErr else { return .unavailable }
            let start = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            guard start.isFinite else { continue }
            let binsPerSecond = Double(peaks.count) / duration
            for frame in 0..<(length / frameBytes) {
                let time = start + Double(frame) / info.mSampleRate
                guard time >= 0, time < duration else { continue }
                let bin = min(peaks.count - 1, Int(time * binsPerSecond))
                for channel in 0..<channels {
                    let amplitude = abs(Float(bytes[frame * channels + channel])) / 32768
                    peaks[bin] = max(peaks[bin], amplitude)
                }
            }
        }
        return reader.status == .completed ? .samples(peaks) : .unavailable
    }
}

struct WaveformView: View {
    let waveform: Waveform
    let color: Color

    var body: some View {
        switch waveform {
        case .samples(let peaks):
            Canvas { context, size in
                let middle = size.height / 2
                let columns = max(1, min(peaks.count, Int(size.width / 2)))
                let step = size.width / CGFloat(columns)
                var shape = Path()
                for column in 0..<columns {
                    let range = (column * peaks.count / columns)..<((column + 1) * peaks.count / columns)
                    let amplitude = peaks[range].max() ?? 0
                    let radius = max(0.5, CGFloat(sqrt(amplitude)) * (middle - 3))
                    let x = (CGFloat(column) + 0.5) * step
                    shape.move(to: CGPoint(x: x, y: middle - radius))
                    shape.addLine(to: CGPoint(x: x, y: middle + radius))
                }
                context.stroke(shape, with: .color(color), lineWidth: max(1, step * 0.72))
            }
        case .loading: Text("正在读取音频波形…").font(.caption)
        case .noAudio: Text("无音轨").font(.caption)
        case .unavailable: Text("波形读取失败").font(.caption)
        }
    }
}
