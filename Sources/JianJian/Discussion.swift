import AppKit
import AVFoundation
import ClipCore
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

struct TextAppearance: Encodable {
    let titleColor: Int
    let subtitleColor: Int
    let style: String
}

struct DiscussionClip: Codable, Identifiable {
    struct Caption: Codable { let start: Double; let end: Double; let text: String }
    struct Part: Codable { let start: Double; let end: Double }
    let parts: [Part]?
    var shortParts: [Part]? = nil
    var forRender: DiscussionClip {
        guard let shortParts, !shortParts.isEmpty, let first = shortParts.first, let last = shortParts.last,
              let captions else { return self }
        let rows = captions.filter { row in shortParts.contains { row.start >= $0.start && row.start < $0.end } }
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
                                    end: offset + (min(row.end, range.end) - range.start), text: row.text))
            }
            offset += range.end - range.start
        }
        return DiscussionClip(parts: nil, captions: captions == nil ? nil : rows, start: 0, end: offset,
                              editedTitle: editedTitle, question: question, reason: reason, quote: quote)
    }
    let captions: [Caption]?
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
    let quote: String
    var id: UUID { firstID }
    enum CodingKeys: String, CodingKey { case start, end, question, reason, quote, captions, parts, shortParts, editedTitle }
}

private struct AnalysisEvent: Decodable {
    let status: String?
    let clips: [DiscussionClip]?
    let error: String?
}

private struct AnalysisFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

extension Editor {
    private var runtime: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/JianJian/analysis-v1")
    }
    var modelsReady: Bool {
        FileManager.default.fileExists(atPath: runtime.appendingPathComponent("ready").path)
    }
    private func script(_ name: String) throws -> URL {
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
        return Data(SHA256.hash(data: data)).base64EncodedString()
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
                    arguments: [try script("analyze").path, source.url.path, String(source.duration)])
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
            if let event = try? JSONDecoder().decode(AnalysisEvent.self, from: Data(line.utf8)) {
                if let status = event.status { analysisStatus = status }
                if let error = event.error { reportedError = error }
                if let result = event.clips { clips = result }
            } else if !line.isEmpty {
                lastMessage = String(line.prefix(420))
            }
        }
        process.waitUntilExit()
        analysisProcess = nil
        try Task.checkCancellation()
        guard process.terminationStatus == 0, reportedError == nil else {
            throw AnalysisFailure(message: reportedError ?? (lastMessage.isEmpty ? "本地分析组件运行失败。" : lastMessage))
        }
        return clips
    }

    func finishDiscussion(_ item: DiscussionClip, speaker: String, music: String?, isolateVocals: Bool,
                          appearance: TextAppearance) {
        guard let clip, !exporting, analysisURL == nil else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = clip.url.deletingPathExtension().lastPathComponent
            + "-成片-" + stamp(item.start).replacingOccurrences(of: ":", with: "-") + ".mp4"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        guard destination.resolvingSymlinksInPath().standardizedFileURL != clip.url.resolvingSymlinksInPath().standardizedFileURL
        else { error = "请选择新的成片路径，保留原视频。"; return }
        pause()
        result = nil
        analysisURL = clip.url
        analysisStatus = "正在准备成片…"
        analysisTask = Task {
            let files = FileManager.default
            let stage = destination.deletingLastPathComponent().appendingPathComponent(".jianjian-" + UUID().uuidString)
            defer {
                try? files.removeItem(at: stage)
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
                }
                try files.createDirectory(at: stage, withIntermediateDirectories: false)
                let job = stage.appendingPathComponent("job.json")
                analysisStatus = "正在识别边缘推广文字…"
                var trim = PromoTrim()
                for range in item.ranges {
                    let detected = try await PromoTrim.detect(url: clip.url, start: range.start, end: range.end)
                    trim.top = max(trim.top, detected.top)
                    trim.bottom = max(trim.bottom, detected.bottom)
                }
                var source = clip.url
                var selection = item
                if item.ranges.count > 1 {
                    analysisStatus = "正在拼接同一话题的片段…"
                    source = stage.appendingPathComponent("joined.mp4")
                    try await exportClip(source: clip.url, ranges: item.ranges, destination: source) { _ in }
                    try Task.checkCancellation()
                    selection = item.joined()
                }
                let request = Job(source: source.path, duration: source == clip.url ? clip.duration : selection.end,
                                  item: selection, title: selection.title(for: clip.displayName),
                                  speaker: speaker, music: music, isolateVocals: isolateVocals,
                                  appearance: appearance, trim: trim)
                try JSONEncoder().encode(request).write(to: job)
                _ = try await runAnalysisProcess(runtime.appendingPathComponent("venv/bin/python").path,
                                                 arguments: [try script("finish").path, job.path])
                try Task.checkCancellation()
                let rendered = stage.appendingPathComponent("render.mp4")
                if files.fileExists(atPath: destination.path) {
                    _ = try files.replaceItemAt(destination, withItemAt: rendered)
                } else {
                    try files.moveItem(at: rendered, to: destination)
                }
                if current == clip.url { result = destination }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func cancelAnalysis() {
        analysisTask?.cancel()
        if let process = analysisProcess, process.isRunning { process.terminate() }
    }
    func setTitle(_ value: String?, for id: UUID) {
        guard let i = index, let j = sources[i].discussion?.firstIndex(where: { $0.id == id }) else { return }
        sources[i].discussion?[j].editedTitle = value
    }

    func chooseDiscussion(_ item: DiscussionClip) {
        guard let i = index, let first = item.ranges.first else { return }
        sources[i].range = first
        result = nil
        seek(item.start)
        toggle(remaining: item.ranges.dropFirst())
    }
}

struct DiscussionPanel: View {
    @ObservedObject var editor: Editor
    @AppStorage("narratorVoice") private var speaker = "zf_xiaoxiao"
    @AppStorage("isolateVocals") private var isolateVocals = true
    @AppStorage("titleRGB") private var titleColor = 0xFFE600
    @AppStorage("subtitleRGB") private var subtitleColor = 0xFFFFFF
    @AppStorage("textStyle") private var style = "comic"

    private func colorBinding(_ rgb: Binding<Int>) -> Binding<Color> {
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

    @AppStorage("musicFile") private var musicFile = ""
    private var selectedMusic: String? {
        if !musicFile.isEmpty { return musicFile }
        let localTrack = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/JianJian/Overturn（反转进行曲）.m4a")
        return FileManager.default.fileExists(atPath: localTrack.path) ? localTrack.path : nil
    }
    @State private var confirmSetup = false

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
                Button(editor.clip?.discussion == nil ? "分析争议片段" : "重新分析") {
                    if editor.modelsReady { editor.analyze() } else { confirmSetup = true }
                }.disabled(editor.clip == nil)
            }
            if editor.analysisURL != editor.current, let items = editor.clip?.discussion {
                if items.isEmpty {
                    Text("本次未找到可讨论的个人观点或分歧。").foregroundStyle(.secondary)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if !items.isEmpty {
                            Picker("艺术字", selection: $style) {
                                Text("漫画立体").tag("comic")
                                Text("霓虹发光").tag("glow")
                                Text("经典描边").tag("outline")
                            }.pickerStyle(.menu)
                            HStack {
                                ColorPicker("标题色", selection: colorBinding($titleColor), supportsOpacity: false)
                                Spacer()
                                ColorPicker("字幕色", selection: colorBinding($subtitleColor), supportsOpacity: false)
                            }
                            Picker("开场口播", selection: $speaker) {
                                Text("小贝").tag("zf_xiaobei")
                                Text("晓晓").tag("zf_xiaoxiao")
                            }.pickerStyle(.menu)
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
                        ForEach(items) { item in
                            VStack(alignment: .leading, spacing: 5) {
                                let automatic = item.automaticTitle(for: editor.clip?.displayName ?? "主播")
                                HStack {
                                    Text("标题").font(.headline)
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
                                if item.ranges.count > 1 {
                                    let total = item.ranges.reduce(0.0) { $0 + ($1.end - $1.start) }
                                    Text("\(item.ranges.count) 段 · 合计 " + stamp(total)).foregroundStyle(.mint)
                                }
                                ForEach(item.ranges.indices, id: \.self) { i in
                                    let range = item.ranges[i]
                                    Text(stamp(range.start) + " – " + stamp(range.end)).font(.caption.monospacedDigit())
                                }
                                Text(item.reason).font(.caption)
                                Text("原话 · " + item.quote).font(.caption).foregroundStyle(.secondary).lineLimit(4)
                                HStack {
                                    Button(item.ranges.count > 1 ? "连续试听" : "选中并试听") { editor.chooseDiscussion(item) }
                                    Button("导出 MP4…") { editor.save(discussion: item) }
                                        .help("导出卡片标出的时间范围")
                                }
                                Button {
                                    let appearance = TextAppearance(titleColor: titleColor,
                                                                    subtitleColor: subtitleColor, style: style)
                                    editor.finishDiscussion(item.forRender, speaker: speaker,
                                                            music: selectedMusic,
                                                            isolateVocals: isolateVocals, appearance: appearance)
                                } label: {
                                    Label("生成成片（16:9）…", systemImage: "wand.and.stars")
                                }.buttonStyle(.borderedProminent).disabled(editor.analysisURL != nil)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            Divider()
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .alert("准备本地分析模型？", isPresented: $confirmSetup) {
            Button("下载并分析") { editor.analyze() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("首次使用需联网下载约 1.4 GB 模型和运行组件。普通话转写与观点分析均在这台 Mac 上完成。")
        }
    }
}
