import Foundation
import CryptoKit

extension Source {
    var feedbackID: String {
        let info = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let identity = "\(url.path)|\(info?.fileSize ?? 0)|\(info?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

private struct ClipFeedback: Codable {
    let source: String
    let start: Double
    let end: Double
    let title: String
    let quote: String
    let vote: Int
    let manual: Bool

    func save() throws {
        let files = FileManager.default
        let folder = files.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/JianJian/clip-feedback")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let key = "\(source)-\(Int((start * 100).rounded()))-\(Int((end * 100).rounded()))"
        let path = folder.appendingPathComponent(key + ".json")
        if vote == 0 {
            if files.fileExists(atPath: path.path) { try files.removeItem(at: path) }
        } else {
            try JSONEncoder().encode(self).write(to: path, options: .atomic)
        }
    }
}

extension Editor {
    func rate(_ item: DiscussionClip, vote: Int) {
        guard let i = index, let source = clip, var items = source.discussion else { return }
        let manual = item.category == "手动高光"
        let evidence = item.forRender.quote
        do {
            try ClipFeedback(source: source.feedbackID, start: item.start, end: item.end,
                             title: item.title(for: source.displayName), quote: evidence,
                             vote: vote, manual: manual).save()
            items.removeAll { $0.id == item.id }
            var updated = item
            updated.feedback = vote
            if vote == 1 {
                items.insert(updated, at: 0)
                previewID = updated.id
            } else if !(manual && vote == 0) {
                items.append(updated)
            }
            sources[i].discussion = items
        } catch { self.error = error.localizedDescription }
    }

    func markHighlight() {
        guard let source = clip else { return }
        let range = source.range
        guard range.end - range.start >= 0.5, range.end - range.start <= 150,
              range.start > 0 || range.end < source.duration else {
            error = "请先在时间线上用 I 和 O 选出 0.5 到 150 秒的片段。"
            return
        }
        if let existing = source.discussion?.first(where: {
            abs($0.start - range.start) < 0.005 && abs($0.end - range.end) < 0.005
        }) {
            rate(existing, vote: 1)
            return
        }
        guard let transcript = source.transcript else {
            error = "请先重新分析一次，读取完整对白。"
            return
        }
        let rows = transcript.filter { $0.start < range.end && $0.end > range.start }
        guard !rows.isEmpty else {
            error = "选区内没有识别到对白，请把相关原话也选进去。"
            return
        }
        let quote = rows.map(\.text).joined()
        let item = DiscussionClip(parts: nil, captions: rows, category: "手动高光",
                                  start: range.start, end: range.end, question: String(quote.prefix(24)),
                                  reason: "你在时间线上补标的片段。", quote: quote)
        rate(item, vote: 1)
        textPreview = .title
    }
}
