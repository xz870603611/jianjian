import AVFoundation
import Vision

struct PromoTrim: Codable {
    var top = 0.0
    var bottom = 0.0

    static func detect(url: URL, start: Double, end: Double) async throws -> PromoTrim {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1920, height: 1440)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        var trim = PromoTrim()
        let labels = ["礼包码", "兑换码", "福利码", "邀请码", "抖音号", "快手号", "直播间号", "推广码", "领礼包"]
        for fraction in [0.1, 0.5, 0.9] {
            try Task.checkCancellation()
            let time = CMTime(seconds: start + (end - start) * fraction, preferredTimescale: 60000)
            guard let frame = try? await generator.image(at: time) else { continue }
            let image = frame.image
            let height = max(1, image.height / 8)
            for y in [0, image.height - height] {
                try Task.checkCancellation()
                let region = CGRect(x: 0, y: y, width: image.width, height: height)
                guard let strip = image.cropping(to: region) else { continue }
                let request = VNRecognizeTextRequest()
                request.recognitionLanguages = ["zh-Hans", "en-US"]
                request.usesLanguageCorrection = false
                request.minimumTextHeight = 0.08
                let handler = VNImageRequestHandler(cgImage: strip, options: [:])
                do { try handler.perform([request]) } catch { continue }
                for observation in request.results ?? [] {
                    let text = observation.topCandidates(1).first?.string.filter { !$0.isWhitespace } ?? ""
                    guard labels.contains(where: { text.contains($0) }) else { continue }
                    let box = observation.boundingBox
                    let fraction = Double(height) / Double(image.height)
                    let depth = (y == 0 ? 1 - box.minY : box.maxY) * fraction
                    guard depth <= 0.09 else { continue }
                    let margin = max(0.008, box.height * fraction * 0.28)
                    if y == 0 {
                        trim.top = max(trim.top, depth + margin)
                    } else {
                        trim.bottom = max(trim.bottom, depth + margin)
                    }
                }
            }
        }
        return trim
    }
}
