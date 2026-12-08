import AVFoundation
import Vision

struct PromoTrim: Codable {
    var top = 0.0
    var bottom = 0.0

    // Vision can block inside a synchronous request. Keep that wait outside the editor.
    static func runWorker(source: URL, start: Double, end: Double, output: URL) -> Never {
        DispatchQueue.global().asyncAfter(deadline: .now() + 20) {
            print("边缘文字识别超时，请重试。")
            exit(1)
        }
        Task.detached {
            do {
                let result = try await detect(url: source, start: start, end: end)
                try JSONEncoder().encode(result).write(to: output, options: .atomic)
                exit(0)
            } catch {
                print(error.localizedDescription)
                exit(1)
            }
        }
        dispatchMain()
    }

    static func detect(url: URL, start: Double, end: Double) async throws -> PromoTrim {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 720)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        var trim = PromoTrim()
        let labels = ["礼包码", "兑换码", "福利码", "邀请码", "抖音号", "快手号", "直播间号", "推广码", "领礼包"]
        for fraction in [0.5, 0.1, 0.9] {
            try Task.checkCancellation()
            let time = CMTime(seconds: start + (end - start) * fraction, preferredTimescale: 60000)
            guard let frame = try? await generator.image(at: time) else { continue }
            let image = frame.image
            let height = max(1, image.height / 8)
            for y in [0, image.height - height] {
                try Task.checkCancellation()
                if (y == 0 ? trim.top : trim.bottom) > 0 { continue }
                // Overlap strips so a label crossing the midpoint stays readable.
                let width = max(1, image.width / 2)
                for x in [0, image.width - width, width / 2] {
                    let region = CGRect(x: x, y: y, width: width, height: height)
                    guard let strip = image.cropping(to: region) else { continue }
                    let request = VNRecognizeTextRequest()
                    request.revision = VNRecognizeTextRequestRevision2
                    request.recognitionLanguages = ["zh-Hans"]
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
                    if (y == 0 ? trim.top : trim.bottom) > 0 { break }
                }
            }
        }
        return trim
    }
}
