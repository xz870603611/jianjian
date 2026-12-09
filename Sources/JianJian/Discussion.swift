import AppKit
import AVFoundation
import AVKit
import ClipCore
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

struct TextAppearance: Encodable {
    let titleColor: Int
    let subtitleColor: Int
    let titleStyle: String
    let subtitleStyle: String
    let titleLayout: TextLayout
    let subtitleLayout: TextLayout
}

struct DiscussionClip: Codable, Identifiable {
    struct Caption: Codable {
        let start: Double
        let end: Double
        var text: String
        var proofread: Bool?
        var original: String?
        var review: String?
    }
    struct Part: Codable { let start: Double; let end: Double }
    let parts: [Part]?
    var shortParts: [Part]? = nil
    var forRender: DiscussionClip {
        guard let shortParts, !shortParts.isEmpty, let first = shortParts.first, let last = shortParts.last,
              let captions else { return self }
        let rows = captions.filter { row in shortParts.contains { row.end > $0.start && row.start < $0.end } }
        return DiscussionClip(parts: shortParts, captions: rows, start: first.start, end: last.end,
                              editedTitle: editedTitle, question: question, reason: reason, quote: rows.map(\.text).joined(separator: " "))
    }
    var ranges: [ClipRange] {
        (parts ?? [Part(start: start, end: end)]).map { ClipRange(start: $0.start, end: $0.end) }
    }
    func joined() -> DiscussionClip {
        var offset = 0.0
        var rows: [Caption] = []
        for range in ranges {
            for row in captions ?? [] where row.end > range.start && row.start < range.end {
                rows.append(Caption(start: offset + (max(row.start, range.start) - range.start),
                                    end: offset + (min(row.end, range.end) - range.start), text: row.text,
                                    proofread: row.proofread))
            }
            offset += range.end - range.start
        }
        return DiscussionClip(parts: nil, captions: captions == nil ? nil : rows, start: 0, end: offset,
                              editedTitle: editedTitle, question: question, reason: reason, quote: quote)
    }
    var captions: [Caption]?
    var category: String?
    var feedback: Int?
    let firstID = UUID()
    let start: Double
    let end: Double
    var editedTitle: String?
    func title(for name: String) -> String {
        if let edited = editedTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !edited.isEmpty {
            return edited
        }
        return automaticTitle(for: name)
    }
    func automaticTitle(for name: String) -> String {
        question.replacingOccurrences(of: "主播", with: name)
    }
    let question: String
    let reason: String
    var quote: String
    var id: UUID { firstID }
    enum CodingKeys: String, CodingKey { case start, end, question, reason, quote, captions, parts, shortParts, editedTitle, category, feedback }
}

private struct AnalysisEvent: Decodable {
    let status: String?
    let clips: [DiscussionClip]?
    let transcript: [DiscussionClip.Caption]?
    let error: String?
}

private struct AnalysisFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

extension Editor {
    fileprivate var runtime: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/JianJian/analysis-v1")
    }
    var modelsReady: Bool {
        FileManager.default.fileExists(atPath: runtime.appendingPathComponent("ready").path)
    }
    fileprivate func script(_ name: String) throws -> URL {
        if let url = Bundle.main.url(forResource: name, withExtension: "py", subdirectory: "Analysis") {
            return url
        }
        guard let url = Bundle.module.url(forResource: name, withExtension: "py", subdirectory: "Analysis") else {
            throw AnalysisFailure(message: "未找到分析组件，请重新构建剪见。")
        }
        return url
    }

    func analysisRevision() -> String? {
        guard let url = try? script("analyze"), let data = try? Data(contentsOf: url) else { return nil }
        let highlights = (try? script("highlights")).flatMap { try? Data(contentsOf: $0) } ?? Data()
        let knowledge = (try? script("knowledge")).flatMap { try? Data(contentsOf: $0) } ?? Data()
        return Data(SHA256.hash(data: data + highlights + knowledge)).base64EncodedString()
    }

    func analyze() {
        guard let source = clip, analysisURL == nil else { return }
        analysisURL = source.url
        analysisStatus = "正在检查音轨…"
        analysisTask = Task {
            defer { analysisURL = nil; analysisTask = nil; analysisProcess = nil }
            do {
                guard try await !AVURLAsset(url: source.url).loadTracks(withMediaType: .audio).isEmpty else {
                    throw AnalysisFailure(message: "这个视频没有音轨，无法从对白中识别讨论片段。")
                }
                if !modelsReady {
                    let interpreters = ["/opt/homebrew/bin/python3.11", "/Library/Frameworks/Python.framework/Versions/3.11/bin/python3.11"]
                    guard let python = interpreters.first(where: FileManager.default.isExecutableFile(atPath:)) else {
                        throw AnalysisFailure(message: "首次安装本地分析组件需要 Python 3.11。可使用 brew install python@3.11 安装。")
                    }
                    analysisStatus = "首次准备分析组件和模型…"
                    _ = try await runAnalysisProcess(python, arguments: [try script("setup").path])
                }
                try Task.checkCancellation()
                analysisStatus = "正在加载本地语音模型…"
                let revision = analysisRevision()
                let items = try await runAnalysisProcess(runtime.appendingPathComponent("venv/bin/python").path,
                    arguments: [try script("analyze").path, source.url.path, String(source.duration), source.feedbackID])
                guard let items else { throw AnalysisFailure(message: "分析未返回结果，请重试。") }
                if let i = sources.firstIndex(where: { $0.url == source.url }) {
                    sources[i].discussionRevision = revision
                    sources[i].discussion = items.filter { $0.start >= 0 && $0.end > $0.start && $0.end <= source.duration }
                }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func runAnalysisProcess(_ executable: String, arguments: [String]) async throws -> [DiscussionClip]? {
        try Task.checkCancellation()
        let process = Process()
        let stream = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["PYTHONUNBUFFERED"] = "1"
        process.environment = environment
        process.standardOutput = stream
        process.standardError = stream
        try process.run()
        analysisProcess = process
        var lastMessage = ""
        var reportedError: String?
        var clips: [DiscussionClip]?
        for try await line in stream.fileHandleForReading.bytes.lines {
            if Task.isCancelled { continue }
            if let event = try? JSONDecoder().decode(AnalysisEvent.self, from: Data(line.utf8)) {
                if let status = event.status { analysisStatus = status }
                if let error = event.error { reportedError = error }
                if let transcript = event.transcript, let i = sources.firstIndex(where: { $0.url == analysisURL }) {
                    sources[i].transcript = transcript
                }
                if let result = event.clips { clips = result }
            } else if !line.isEmpty {
                lastMessage = String(line.prefix(420))
            }
        }
        await Task.detached { process.waitUntilExit() }.value
        analysisProcess = nil
        try Task.checkCancellation()
        guard process.terminationStatus == 0, reportedError == nil else {
            throw AnalysisFailure(message: reportedError ?? (lastMessage.isEmpty ? "本地分析组件运行失败。" : lastMessage))
        }
        return clips
    }

    func movieDestination(_ filename: String, source: URL) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = filename
        guard panel.runModal() == .OK, let destination = panel.url else { return nil }
        guard destination.resolvingSymlinksInPath().standardizedFileURL != source.resolvingSymlinksInPath().standardizedFileURL
        else { error = "请选择新的成片路径，保留原视频。"; return nil }
        return destination
    }

    func saveFinished(_ stage: URL, to destination: URL) throws {
        let files = FileManager.default
        let folder = destination.deletingLastPathComponent()
        let name = destination.deletingPathExtension().lastPathComponent
        var covers: [URL] = []
        do {
            for (file, label) in [("desktop.jpg", "横版封面"), ("mobile.jpg", "手机封面")] {
                var cover = folder.appendingPathComponent("\(name)-\(label).jpg")
                var number = 2
                while files.fileExists(atPath: cover.path) {
                    cover = folder.appendingPathComponent("\(name)-\(label)-\(number).jpg")
                    number += 1
                }
                try files.copyItem(at: stage.appendingPathComponent(file), to: cover)
                covers.append(cover)
            }
            let rendered = stage.appendingPathComponent("render.mp4")
            if files.fileExists(atPath: destination.path) {
                _ = try files.replaceItemAt(destination, withItemAt: rendered)
            } else {
                try files.moveItem(at: rendered, to: destination)
            }
        } catch {
            for cover in covers { try? files.removeItem(at: cover) }
            throw error
        }
    }

    func finishDiscussion(_ item: DiscussionClip, speaker: String, music: String?, isolateVocals: Bool,
                          appearance: TextAppearance, preview: Bool = false, draft: Bool = false) {
        guard let clip, !exporting, analysisURL == nil else { return }
        let filename = clip.url.deletingPathExtension().lastPathComponent
            + "-成片-" + stamp(item.start).replacingOccurrences(of: ":", with: "-") + ".mp4"
        let destination = (preview || draft) ? nil : movieDestination(filename, source: clip.url)
        guard preview || draft || destination != nil else { return }
        pause()
        if !preview { result = nil }
        analysisURL = clip.url
        analysisStatus = "正在准备成片…"
        analysisTask = Task {
            let files = FileManager.default
            let folder = destination?.deletingLastPathComponent() ?? files.temporaryDirectory
            let stage = folder.appendingPathComponent(".jianjian-" + UUID().uuidString)
            var retainedForPreview = false
            defer {
                if !retainedForPreview { try? files.removeItem(at: stage) }
                joiningSession = nil
                analysisURL = nil; analysisTask = nil; analysisProcess = nil
            }
            do {
                struct Job: Encodable {
                    let source: String
                    let duration: Double
                    let item: DiscussionClip
                    let title: String
                    let speaker: String
                    let music: String?
                    let isolateVocals: Bool
                    let appearance: TextAppearance
                    let trim: PromoTrim
                    let draft: Bool
                    let planned = true
                }
                try files.createDirectory(at: stage, withIntermediateDirectories: false)
                let job = stage.appendingPathComponent("job.json")
                struct PlanningRequest: Encodable {
                    let item: DiscussionClip
                    let title: String
                    let speaker: String
                    let planEdit = true
                }
                struct Plan: Decodable {
                    let parts: [DiscussionClip.Part]
                    let duration: Double
                }
                analysisStatus = "正在测量口播时长，整理事件…"
                let planning = PlanningRequest(item: item, title: item.title(for: clip.displayName), speaker: speaker)
                try JSONEncoder().encode(planning).write(to: job)
                _ = try await runAnalysisProcess(runtime.appendingPathComponent("venv/bin/python").path,
                                                 arguments: [try script("finish").path, job.path])
                try Task.checkCancellation()
                let plan = try JSONDecoder().decode(Plan.self, from: Data(contentsOf: stage.appendingPathComponent("plan.json")))
                var planned = item
                planned.shortParts = plan.parts
                let item = planned.forRender
                guard let executable = Bundle.main.executableURL else {
                    throw AnalysisFailure(message: "无法启动文字识别组件。")
                }
                var trim = PromoTrim()
                for (index, range) in item.ranges.enumerated() {
                    try Task.checkCancellation()
                    analysisStatus = "预计 \(String(format: "%.1f", plan.duration)) 秒 · 边缘识别 \(index + 1)/\(item.ranges.count)"
                    let output = stage.appendingPathComponent("trim-\(index).json")
                    _ = try await runAnalysisProcess(executable.path, arguments: [
                        "--detect-promo", clip.url.path, String(range.start), String(range.end), output.path
                    ])
                    try Task.checkCancellation()
                    let detected = try JSONDecoder().decode(PromoTrim.self, from: Data(contentsOf: output))
                    trim.top = max(trim.top, detected.top)
                    trim.bottom = max(trim.bottom, detected.bottom)
                }
                var source = clip.url
                var selection = item
                if item.ranges.count > 1 {
                    analysisStatus = "正在拼接同一话题的片段…"
                    source = stage.appendingPathComponent("joined.mp4")
                    try await exportClip(source: clip.url, ranges: item.ranges, destination: source) { session in
                        self.joiningSession = session
                        if Task.isCancelled { session.cancelExport() }
                    }
                    joiningSession = nil
                    try Task.checkCancellation()
                    selection = item.joined()
                }
                let request = Job(source: source.path, duration: source == clip.url ? clip.duration : selection.end,
                                  item: selection, title: selection.title(for: clip.displayName),
                                  speaker: speaker, music: music, isolateVocals: isolateVocals,
                                  appearance: appearance, trim: trim, draft: draft)
                try JSONEncoder().encode(request).write(to: job)
                _ = try await runAnalysisProcess(runtime.appendingPathComponent("venv/bin/python").path,
                                                 arguments: [try script("finish").path, job.path])
                try Task.checkCancellation()
                if let destination {
                    try saveFinished(stage, to: destination)
                    if current == clip.url { result = destination }
                } else if current == clip.url {
                    pause()
                    if draft {
                        self.draft = try EditDraft(folder: stage, source: clip.url, filename: filename)
                    } else {
                        finishedPreview = FinishedPreview(folder: stage, source: clip.url, filename: filename)
                    }
                    retainedForPreview = true
                }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func renderDraft(_ draft: EditDraft, appearance: TextAppearance, preview: Bool) {
        guard analysisURL == nil else { return }
        let target = preview ? nil : movieDestination(draft.filename, source: draft.source)
        guard preview || target != nil else { return }
        draft.seek(draft.position)
        analysisURL = draft.source
        analysisStatus = "正在合成多轨草稿…"
        analysisTask = Task {
            struct Request: Encodable {
                let timeline: [TimelinePiece]
                let folder: String
                let appearance: TextAppearance
            }
            let files = FileManager.default
            let parent = target?.deletingLastPathComponent() ?? files.temporaryDirectory
            let stage = parent.appendingPathComponent(".jianjian-" + UUID().uuidString)
            var retained = false
            defer {
                if !retained { try? files.removeItem(at: stage) }
                analysisURL = nil
                analysisTask = nil
                analysisProcess = nil
            }
            do {
                try files.createDirectory(at: stage, withIntermediateDirectories: false)
                let job = stage.appendingPathComponent("timeline.json")
                let request = Request(timeline: draft.pieces, folder: draft.folder.path, appearance: appearance)
                try JSONEncoder().encode(request).write(to: job)
                _ = try await runAnalysisProcess(runtime.appendingPathComponent("venv/bin/python").path,
                                                 arguments: [try script("finish").path, job.path])
                try Task.checkCancellation()
                if let target {
                    try saveFinished(stage, to: target)
                    result = target
                } else {
                    finishedPreview = FinishedPreview(folder: stage, source: draft.source, filename: draft.filename)
                    retained = true
                }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func cancelAnalysis() {
        guard let task = analysisTask, !task.isCancelled else { return }
        analysisStatus = "正在取消…"
        task.cancel()
        joiningSession?.cancelExport()
        guard let process = analysisProcess, process.isRunning else { return }
        process.terminate()
        // A native framework may still be waiting when SIGTERM arrives.
        Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard process.isRunning else { return }
            let pid = process.processIdentifier
            if getpgid(pid) == pid {
                killpg(pid, SIGKILL)
            } else {
                kill(pid, SIGKILL)
            }
        }
    }
    func setTitle(_ value: String?, for id: UUID) {
        guard let i = index, let j = sources[i].discussion?.firstIndex(where: { $0.id == id }) else { return }
        previewID = id
        textPreview = .title
        sources[i].discussion?[j].editedTitle = value
    }

    func confirmCaption(_ row: DiscussionClip.Caption, text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, let index, var source = clip, var transcript = source.transcript,
              let position = transcript.firstIndex(where: { $0.start == row.start && $0.end == row.end }) else { return }
        var updated = row
        updated.original = row.original ?? row.text
        updated.text = value
        updated.review = nil
        updated.proofread = true
        transcript[position] = updated
        source.transcript = transcript
        source.discussion = source.discussion?.map { item in
            guard var rows = item.captions,
                  let i = rows.firstIndex(where: { $0.start == row.start && $0.end == row.end }) else { return item }
            var changed = item
            rows[i] = updated
            changed.captions = rows
            changed.quote = rows.map(\.text).joined()
            return changed
        }
        sources[index] = source
    }

    func chooseDiscussion(_ item: DiscussionClip) {
        guard let i = index, let first = item.ranges.first else { return }
        previewID = item.id
        textPreview = .subtitle
        sources[i].range = first
        result = nil
        seek(item.start)
        toggle(remaining: item.ranges.dropFirst())
    }
}

protocol TextStyleControls {}
extension TextStyleControls {
    func stylePicker(_ label: String, selection: Binding<String>) -> some View {
        Picker(label, selection: selection) {
            Text("抖音风·红蓝错位").tag("offset")
            Text("发光粗描边").tag("halo")
            Text("漫画立体").tag("comic")
            Text("霓虹发光").tag("glow")
            Text("经典描边").tag("outline")
        }.pickerStyle(.menu)
    }

    func colorBinding(_ rgb: Binding<Int>) -> Binding<Color> {
        Binding(get: {
            let value = rgb.wrappedValue
            return Color(.sRGB, red: Double(value >> 16 & 255) / 255,
                         green: Double(value >> 8 & 255) / 255, blue: Double(value & 255) / 255)
        }, set: { color in
            guard let value = NSColor(color).usingColorSpace(.sRGB) else { return }
            let red = Int((value.redComponent * 255).rounded())
            let green = Int((value.greenComponent * 255).rounded())
            let blue = Int((value.blueComponent * 255).rounded())
            rgb.wrappedValue = (red << 16) | (green << 8) | blue
        })
    }

}

struct DiscussionPanel: View, TextStyleControls {
    @ObservedObject var editor: Editor
    @AppStorage("narratorVoice") private var speaker = "zf_xiaoxiao"
    @AppStorage("isolateVocals") private var isolateVocals = true
    @AppStorage("titleRGB") private var titleColor = 0xFFE600
    @AppStorage("subtitleRGB") private var subtitleColor = 0xFFFFFF
    @AppStorage("titleStyle") private var titleStyle = UserDefaults.standard.string(forKey: "textStyle") ?? "comic"
    @AppStorage("subtitleStyle") private var subtitleStyle = UserDefaults.standard.string(forKey: "textStyle") ?? "comic"

    @AppStorage("musicFile") private var musicFile = ""
    private var selectedMusic: String? {
        if !musicFile.isEmpty { return musicFile }
        let localTrack = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/JianJian/Overturn（反转进行曲）.m4a")
        return FileManager.default.fileExists(atPath: localTrack.path) ? localTrack.path : nil
    }
    private func render(_ item: DiscussionClip, preview: Bool, draft: Bool = false) {
        let appearance = TextAppearance(titleColor: titleColor, subtitleColor: subtitleColor,
                                        titleStyle: titleStyle, subtitleStyle: subtitleStyle,
                                        titleLayout: editor.titleLayout, subtitleLayout: editor.subtitleLayout)
        editor.finishDiscussion(item, speaker: speaker, music: selectedMusic,
                                isolateVocals: isolateVocals, appearance: appearance, preview: preview, draft: draft)
    }

    @FocusState private var editingTitle: UUID?
    @State private var confirmSetup = false
    @State private var showRejected = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if editor.analysisURL != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(editor.analysisStatus).font(.caption)
                    Spacer()
                    Button("取消") { editor.cancelAnalysis() }
                }
            } else {
                HStack {
                    if let item = editor.previewItem {
                        Button("AI 一键成片") { render(item, preview: false, draft: true) }
                            .buttonStyle(.borderedProminent)
                    }
                    Button(editor.clip?.discussion == nil ? "分析观点和高光" : "重新分析") {
                        if editor.modelsReady { editor.analyze() } else { confirmSetup = true }
                    }
                }.disabled(editor.clip == nil)
            }
            if editor.analysisURL != editor.current, let items = editor.clip?.discussion {
                HStack {
                    Button("补标选区") { editor.markHighlight() }
                        .help("在时间线上用 I 和 O 设置范围，再标为值得剪")
                    if items.contains(where: { $0.feedback == -1 }) {
                        Button(showRejected ? "隐藏误判" : "查看误判") { showRejected.toggle() }
                    }
                }
                if !items.isEmpty {
                    Text("值得剪和误判会保存在本机，后续按相似原话调整推荐。").font(.caption).foregroundStyle(.secondary)
                }
                let count = editor.clip?.transcript?.count ?? 0
                let visibleItems = items.filter { showRejected || $0.feedback != -1 }
                if items.isEmpty {
                    Text(count == 0 ? "没识别到对白，请检查原声音轨是否清晰。" :
                         "已转写 \(count) 段对白，暂未匹配到高光。用 I 和 O 标记范围，再点「补标选区」。")
                        .foregroundStyle(.secondary)
                } else if visibleItems.isEmpty {
                    Text("所有候选都已标为误判，点击「查看误判」可恢复。").foregroundStyle(.secondary)
                } else {
                    Text("已转写 \(count) 段对白 · \(visibleItems.count) 条候选").font(.caption).foregroundStyle(.mint)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let transcript = editor.clip?.transcript {
                            CaptionReview(editor: editor, transcript: transcript).id(editor.current)
                        }
                        if !items.isEmpty {
                            stylePicker("标题艺术字", selection: $titleStyle)
                            stylePicker("字幕艺术字", selection: $subtitleStyle)
                            HStack {
                                ColorPicker("标题色", selection: colorBinding($titleColor), supportsOpacity: false)
                                Spacer()
                                ColorPicker("字幕色", selection: colorBinding($subtitleColor), supportsOpacity: false)
                            }
                            Text("含口播优先 16 秒内，保留必要的前因后果。导出时另存横竖封面。").font(.caption).foregroundStyle(.secondary)
                            TitleAudition(editor: editor, speaker: $speaker)
                            Toggle("分离原片背景音乐", isOn: $isolateVocals)
                            HStack {
                                Button("配乐…") {
                                    let panel = NSOpenPanel()
                                    panel.allowedContentTypes = [.audio]
                                    if panel.runModal() == .OK, let url = panel.url { musicFile = url.path }
                                }
                                Text(selectedMusic.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } ?? "童趣进行曲")
                                    .lineLimit(1).truncationMode(.middle)
                                if !musicFile.isEmpty {
                                    Button("重置") { musicFile = "" }
                                }
                            }
                        }
                        ForEach(visibleItems) { item in
                            VStack(alignment: .leading, spacing: 5) {
                                let automatic = item.automaticTitle(for: editor.clip?.displayName ?? "主播")
                                HStack {
                                    Text("标题").font(.headline)
                                    if editor.previewItem?.id == item.id {
                                        Text("当前预览").font(.caption).foregroundStyle(.mint)
                                    } else {
                                        Button("选为预览") {
                                            editor.previewID = item.id
                                            editor.textPreview = .title
                                        }.controlSize(.small)
                                    }
                                    Spacer()
                                    if item.editedTitle != nil {
                                        Button("恢复原标题") { editor.setTitle(nil, for: item.id) }
                                            .controlSize(.small)
                                    }
                                }
                                TextField(automatic, text: Binding(
                                    get: { item.editedTitle ?? automatic },
                                    set: { editor.setTitle($0, for: item.id) }
                                ), axis: .vertical)
                                .lineLimit(2...5)
                                .textFieldStyle(.roundedBorder)
                                .accessibilityLabel("标题")
                                .focused($editingTitle, equals: item.id)
                                if item.ranges.count > 1 {
                                    let total = item.ranges.reduce(0.0) { $0 + ($1.end - $1.start) }
                                    Text("\(item.ranges.count) 段 · 合计 " + stamp(total)).foregroundStyle(.mint)
                                }
                                ForEach(item.ranges.indices, id: \.self) { i in
                                    let range = item.ranges[i]
                                    Text(stamp(range.start) + " – " + stamp(range.end)).font(.caption.monospacedDigit())
                                }
                                HStack {
                                    Text(item.category ?? "讨论观点").foregroundStyle(.mint)
                                    Spacer()
                                    Button(item.feedback == 1 ? "撤销采纳" : "值得剪") {
                                        editor.rate(item, vote: item.feedback == 1 ? 0 : 1)
                                    }
                                    Button(item.feedback == -1 ? "撤销误判" : "误判") {
                                        editor.rate(item, vote: item.feedback == -1 ? 0 : -1)
                                    }
                                }.font(.caption).controlSize(.small)
                                Text(item.reason).font(.caption)
                                Text("原话 · " + item.quote).font(.caption).foregroundStyle(.secondary).lineLimit(4)
                                HStack {
                                    Button(item.ranges.count > 1 ? "连续试听" : "选中并试听") { editor.chooseDiscussion(item) }
                                    Button("导出 MP4…") { editor.save(discussion: item) }
                                        .help("导出卡片标出的时间范围")
                                }
                                HStack {
                                    Button("预览成片") { render(item, preview: true) }
                                    Button("直接导出…") { render(item, preview: false) }
                                        .buttonStyle(.borderedProminent)
                                }.disabled(editor.analysisURL != nil || editor.exporting)
                                Button("AI 一键成片 · 编辑草稿") { render(item, preview: false, draft: true) }
                                    .buttonStyle(.borderedProminent)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            Divider()
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .onChange(of: editingTitle) { id in
            if let id {
                editor.previewID = id
                editor.textPreview = .title
            }
        }
        .onChange(of: titleStyle) { _ in editor.textPreview = .title }
        .onChange(of: subtitleStyle) { _ in editor.textPreview = .subtitle }
        .onChange(of: titleColor) { _ in editor.textPreview = .title }
        .onChange(of: subtitleColor) { _ in editor.textPreview = .subtitle }
        .alert("准备本地分析模型？", isPresented: $confirmSetup) {
            Button("下载并分析") { editor.analyze() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("首次使用需联网下载约 1.4 GB 模型和运行组件。普通话转写与观点分析均在这台 Mac 上完成。")
        }
    }
}

final class FinishedPreview: Identifiable {
    let folder: URL
    let source: URL
    let filename: String
    let player: AVPlayer

    init(folder: URL, source: URL, filename: String) {
        self.folder = folder
        self.source = source
        self.filename = filename
        player = AVPlayer(url: folder.appendingPathComponent("render.mp4"))
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }
}

struct FinishedPreviewView: View {
    let preview: FinishedPreview
    @ObservedObject var editor: Editor
    @Environment(\.dismiss) private var dismiss
    @State private var tab = "video"
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 14) {
            Picker("成片预览", selection: $tab) {
                Text("成片").tag("video")
                Text("横版封面").tag("desktop")
                Text("手机封面").tag("mobile")
            }.pickerStyle(.segmented).labelsHidden().frame(width: 320)
            ZStack {
                Color.black
                if tab == "video" {
                    VideoPlayer(player: preview.player)
                } else if let cover = NSImage(contentsOf: preview.folder.appendingPathComponent(tab + ".jpg")) {
                    Image(nsImage: cover).resizable().scaledToFit()
                } else {
                    Text("封面读取失败")
                }
            }.frame(width: 704, height: 396)
            HStack {
                Button("返回调整") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
                Button("保存成片和封面…") {
                    preview.player.pause()
                    guard let url = editor.movieDestination(preview.filename, source: preview.source) else {
                        failure = editor.error
                        editor.error = nil
                        return
                    }
                    do {
                        try editor.saveFinished(preview.folder, to: url)
                        editor.result = url
                        dismiss()
                    } catch {
                        failure = error.localizedDescription
                    }
                }.buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
        .onAppear { preview.player.play() }
        .onChange(of: tab) { if $0 != "video" { preview.player.pause() } }
        .onDisappear { preview.player.pause() }
    }
}

private struct TitleAudition: View {
    @ObservedObject var editor: Editor
    @Binding var speaker: String
    @State private var requestID: UUID?
    @State private var player: AVAudioPlayer?
    @State private var cached: Data?
    @State private var duration: Double?

    private var title: String {
        editor.previewItem?.title(for: editor.clip?.displayName ?? "主播") ?? ""
    }

    private var buttonTitle: String {
        if requestID == nil { return "试听标题" }
        return player == nil ? "取消生成" : "停止试听"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Picker("开场口播", selection: $speaker) {
                    Text("小贝").tag("zf_xiaobei")
                    Text("晓晓").tag("zf_xiaoxiao")
                }.pickerStyle(.menu)
                Button(buttonTitle) {
                    if requestID != nil {
                        stop()
                    } else {
                        editor.pause()
                        requestID = UUID()
                    }
                }.disabled(title.isEmpty)
            }
            if requestID != nil && player == nil {
                ProgressView("正在生成口播…").controlSize(.small)
            } else if !title.isEmpty {
                HStack {
                    Text(title).lineLimit(2)
                    if let duration { Text(String(format: "%.1f 秒", duration)).fixedSize() }
                }.font(.caption).foregroundStyle(.secondary)
            }
        }
        .task(id: requestID) {
            guard let id = requestID else { return }
            await audition(id)
        }
        .onChange(of: title) { _ in reset() }
        .onChange(of: speaker) { _ in reset() }
        .onChange(of: editor.previewItem?.id) { _ in reset() }
        .onChange(of: editor.playing) { if $0 { stop() } }
        .onDisappear { stop() }
    }

    private func stop() {
        player?.stop()
        player = nil
        requestID = nil
    }

    private func reset() {
        stop()
        cached = nil
        duration = nil
    }

    @MainActor private func audition(_ id: UUID) async {
        defer { if requestID == id { stop() } }
        do {
            if cached == nil {
                let data = try await synthesize()
                try Task.checkCancellation()
                guard requestID == id else { return }
                cached = data
            }
            guard let cached, requestID == id else { return }
            let audio = try AVAudioPlayer(data: cached)
            guard audio.play() else { throw AnalysisFailure(message: "无法播放口播，请检查音频输出。") }
            player = audio
            duration = audio.duration
            while audio.isPlaying {
                try await Task.sleep(nanoseconds: 80000000)
            }
        } catch {
            if !Task.isCancelled && requestID == id { editor.error = error.localizedDescription }
        }
    }

    @MainActor private func synthesize() async throws -> Data {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let job = folder.appendingPathComponent("voice.json")
        let input: [String: Any] = ["previewVoice": true, "speaker": speaker, "title": title]
        try JSONSerialization.data(withJSONObject: input).write(to: job)
        let process = Process()
        process.executableURL = editor.runtime.appendingPathComponent("venv/bin/python")
        process.arguments = [try editor.script("finish").path, job.path]
        process.environment = ProcessInfo.processInfo.environment.merging(["PYTHONDONTWRITEBYTECODE": "1"]) { _, new in new }
        let log = folder.appendingPathComponent("output.log")
        try Data().write(to: log)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        process.standardOutput = output
        process.standardError = output
        try Task.checkCancellation()
        try process.run()
        await withTaskCancellationHandler {
            await Task.detached { process.waitUntilExit() }.value
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else {
            let messages = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
            let reason = messages.reversed().compactMap {
                try? JSONDecoder().decode(AnalysisEvent.self, from: Data($0.utf8)).error
            }.first
            throw AnalysisFailure(message: reason ?? "生成口播失败，请重试。")
        }
        return try Data(contentsOf: folder.appendingPathComponent("voice.wav"))
    }
}


private struct CaptionReview: View {
    @ObservedObject var editor: Editor
    let transcript: [DiscussionClip.Caption]
    @State private var editing: Double?
    @State private var proposed = ""

    var body: some View {
        let changes = transcript.filter { $0.original != nil || $0.review != nil }
        if !changes.isEmpty {
            DisclosureGroup("字幕校对 · 已修正 \(changes.filter { $0.original != nil }.count) · 待核对 \(changes.filter { $0.review != nil }.count)") {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(changes.indices, id: \.self) { index in
                        let row = changes[index]
                        HStack {
                            Button(stamp(row.start) + "  回听") {
                                editor.textPreview = .original
                                editor.seek(row.start)
                                editor.toggle(audition: ClipRange(start: row.start, end: row.end))
                            }
                            Button("校对") {
                                proposed = row.text
                                editing = row.start
                            }
                        }.controlSize(.small)
                        if let original = row.original {
                            Text("初识别 · " + original).foregroundStyle(.secondary)
                        }
                        Text("字幕 · " + row.text)
                        if let review = row.review {
                            Text(review).foregroundStyle(.orange)
                        }
                        if editing == row.start {
                            TextField("校对字幕", text: $proposed, axis: .vertical)
                            HStack {
                                Button("确认字幕") {
                                    editor.confirmCaption(row, text: proposed)
                                    editing = nil
                                }.disabled(proposed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                Button("取消") { editing = nil }
                            }.controlSize(.small)
                        }
                        Divider()
                    }
                }.font(.caption)
            }
        }
    }
}
