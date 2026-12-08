#if DEBUG
import AppKit
import Foundation

struct DevelopmentSession: Codable {
    struct Item: Codable {
        let url: URL
        let start: Double
        let end: Double
        let speakerName: String?
        let discussionRevision: String?
        let discussion: [DiscussionClip]?
        let transcript: [DiscussionClip.Caption]?
    }
    let items: [Item]
    let current: URL?
    let position: Double
}

extension Editor {
    func enableDevelopmentReload() {
        guard let path = ProcessInfo.processInfo.environment["JIANJIAN_DEV_SESSION"] else { return }
        let file = URL(fileURLWithPath: path)
        let request = file.deletingLastPathComponent().appendingPathComponent("reload")
        if let data = try? Data(contentsOf: file),
           let session = try? JSONDecoder().decode(DevelopmentSession.self, from: data) {
            ingest(session.items.map(\.url).filter { FileManager.default.fileExists(atPath: $0.path) }) {
                let revision = self.analysisRevision()
                var refreshCurrent = false
                for item in session.items {
                    if let i = self.sources.firstIndex(where: { $0.url == item.url }) {
                        self.sources[i].speakerName = item.speakerName
                        if let revision, item.discussionRevision == revision {
                            self.sources[i].discussionRevision = revision
                            self.sources[i].discussion = item.discussion
                            self.sources[i].transcript = item.transcript
                        } else if item.url == session.current, item.discussion != nil {
                            refreshCurrent = true
                        }
                        let end = min(item.end, self.sources[i].duration)
                        if item.start >= 0, item.start < end {
                            self.sources[i].range.start = item.start
                            self.sources[i].range.end = end
                        }
                    }
                }
                if let url = session.current, self.sources.contains(where: { $0.url == url }) {
                    self.select(url)
                    self.seek(session.position)
                    if refreshCurrent && self.modelsReady { self.analyze() }
                }
            }
        }
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self else { return }
                guard FileManager.default.fileExists(atPath: request.path),
                      self.draft == nil, !self.importing, !self.exporting, self.analysisURL == nil, NSApp.modalWindow == nil else { continue }
                let session = DevelopmentSession(items: self.sources.map {
                    .init(url: $0.url, start: $0.range.start, end: $0.range.end, speakerName: $0.speakerName, discussionRevision: $0.discussionRevision, discussion: $0.discussion, transcript: $0.transcript)
                }, current: self.current, position: self.position)
                do {
                    try JSONEncoder().encode(session).write(to: file, options: .atomic)
                    NSApp.terminate(nil)
                    return
                } catch {
                    try? FileManager.default.removeItem(at: request)
                    self.error = "开发会话保存失败：" + error.localizedDescription
                }
            }
        }
    }
}
#endif
