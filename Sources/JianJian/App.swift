import ClipCore
import SwiftUI
import AVKit
import UniformTypeIdentifiers

private let mint = Color(red: 0.43, green: 0.92, blue: 0.74)
private let panel = Color(red: 0.11, green: 0.12, blue: 0.14)

struct Monitor: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.player = player
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {}
}

struct Workspace: View {
    @StateObject private var editor = Editor()
    @AppStorage("showDiscussionPanel") private var showDiscussion = false
    private var busy: Bool { editor.importing || editor.exporting }
    var body: some View {
        Group {
            if let draft = editor.draft {
                DraftWorkspace(editor: editor, draft: draft)
            } else {
                sourceWorkspace
            }
        }
        .preferredColorScheme(.dark).tint(mint)
        .sheet(item: $editor.finishedPreview) { preview in
            FinishedPreviewView(preview: preview, editor: editor)
        }
        .alert("剪见", isPresented: Binding(get: { editor.error != nil }, set: { if !$0 { editor.error = nil } })) {
            Button("好") { editor.error = nil }
        } message: { Text(editor.error ?? "") }
    }

    private var sourceWorkspace: some View {
        VStack(spacing: 1) {
            HStack(spacing: 12) {
                Image(systemName: "scissors").foregroundStyle(mint)
                Text("剪见").font(.title2.bold())
                Spacer()
                if editor.exporting {
                    ProgressView(value: editor.progress).frame(width: 90)
                    Button("取消导出") { editor.session?.cancelExport() }
                } else {
                    if let url = editor.result {
                        Button("在 Finder 中显示成片") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    }
                    Button { editor.save() } label: { Label("导出 MP4", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.borderedProminent).tint(mint).foregroundStyle(.black)
                        .disabled(editor.clip == nil || busy)
                }
            }.padding(.horizontal, 20).frame(height: 54).background(panel)
            HStack(spacing: 1) {
                VStack(alignment: .leading, spacing: 16) {
                    Picker("侧栏", selection: $showDiscussion) {
                        Text("素材").tag(false)
                        Text("AI 高光").tag(true)
                    }.pickerStyle(.segmented).labelsHidden()
                    if showDiscussion {
                        DiscussionPanel(editor: editor)
                    } else {
                        HStack {
                            Text("素材").font(.headline)
                            Spacer()
                            Button {
                                if let url = editor.current { editor.removeSource(url) }
                            } label: { Image(systemName: "minus") }
                            .disabled(editor.current == nil)
                            .accessibilityLabel("移除选中素材")
                            .help("从素材列表移除选中视频")
                            Button { editor.choose() } label: { Image(systemName: "plus") }.help("导入视频")
                        }
                        if editor.importing { ProgressView("正在读取视频…").controlSize(.small) }
                        ScrollView {
                            VStack(spacing: 6) {
                                ForEach(editor.sources) { item in
                                    Button { editor.select(item.url) } label: {
                                        HStack {
                                            if let image = item.thumbnail {
                                                Image(nsImage: image).resizable().scaledToFill().frame(width: 52, height: 34).clipped()
                                            }
                                            VStack(alignment: .leading) {
                                                Text(item.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                                Text(stamp(item.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                        }.padding(7).background(item.url == editor.current ? mint.opacity(0.16) : .clear)
                                            .cornerRadius(5)
                                    }.buttonStyle(.plain)
                                    .contextMenu {
                                        Button("从素材列表移除") { editor.removeSource(item.url) }
                                    }
                                }
                            }
                        }
                    }
                }.padding(14).frame(width: showDiscussion ? 278 : 215).background(panel)
                VStack(spacing: 0) {
                    HStack {
                        Text("播放器").font(.headline)
                        if showDiscussion, editor.previewItem != nil {
                            Picker("文字预览", selection: $editor.textPreview) {
                                Text("原片").tag(Editor.TextPreview.original)
                                Text("标题预览").tag(Editor.TextPreview.title)
                                Text("字幕预览").tag(Editor.TextPreview.subtitle)
                            }.pickerStyle(.segmented).labelsHidden().frame(width: 242)
                        }
                        Spacer()
                        Text(editor.current?.lastPathComponent ?? "").lineLimit(1).foregroundStyle(.secondary)
                    }.padding(14)
                    ZStack {
                        Color.black
                        if let clip = editor.clip {
                            Monitor(player: editor.player)
                                .overlay {
                                    if showDiscussion, let item = editor.previewItem, editor.textPreview != .original {
                                        LiveTextPreview(item: item, name: clip.displayName,
                                                        title: editor.textPreview == .title,
                                                        position: editor.position, playing: editor.playing,
                                                        layout: editor.textPreview == .title ? $editor.titleLayout : $editor.subtitleLayout)
                                            .id(editor.textPreview)
                                    }
                                }
                        } else {
                            VStack(spacing: 14) {
                                Image(systemName: "film.stack").font(.system(size: 40, weight: .light)).foregroundStyle(mint)
                                Text("拖入视频开始剪辑").font(.title3)
                                Button("选择视频…") { editor.choose() }
                            }
                        }
                    }
                    HStack {
                        Button { editor.toggle() } label: { Image(systemName: editor.playing ? "pause.fill" : "play.fill") }
                            .keyboardShortcut(.space, modifiers: []).help("播放所选片段")
                        Text(stamp(editor.position)).foregroundStyle(mint)
                        Text("/  " + stamp(editor.clip?.duration ?? 0)).foregroundStyle(.secondary)
                        Spacer()
                    }.font(.body.monospacedDigit()).padding(12).disabled(editor.clip == nil)
                }.background(panel)
            }.disabled(busy)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("时间线").font(.headline)
                    Spacer()
                    if let clip = editor.clip { Text("片段时长  " + stamp(clip.range.end - clip.range.start)).monospacedDigit().foregroundStyle(mint) }
                }
                if let clip = editor.clip {
                    GeometryReader { geo in
                        let width = geo.size.width
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.08))
                            Rectangle().fill(mint.opacity(0.23)).frame(width: width * (clip.range.end - clip.range.start) / clip.duration)
                                .offset(x: width * clip.range.start / clip.duration)
                            WaveformView(waveform: clip.waveform, color: mint)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .allowsHitTesting(false)
                            Rectangle().fill(.white).frame(width: 2).offset(x: min(width-2, width * editor.position / clip.duration))
                        }.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0).onChanged { value in
                            editor.seek(value.location.x / width * clip.duration)
                        }).accessibilityLabel("时间线，拖动定位播放头")
                    }.frame(height: 48)
                    .task(id: clip.id) {
                        guard case .loading = clip.waveform else { return }
                        let waveform = (try? await Waveform.read(url: clip.url, duration: clip.duration)) ?? .unavailable
                        guard !Task.isCancelled, let index = editor.index, editor.sources[index].id == clip.id else { return }
                        editor.sources[index].waveform = waveform
                    }
                    HStack {
                        Button("设为入点  I") { editor.mark(true) }.keyboardShortcut("i", modifiers: [])
                        Text(stamp(clip.range.start))
                        Button("设为出点  O") { editor.mark(false) }.keyboardShortcut("o", modifiers: [])
                        Text(stamp(clip.range.end))
                        Spacer()
                        Button("重置选区") {
                            if let i = editor.index { editor.sources[i].range = ClipRange(start: 0, end: clip.duration); editor.seek(0); editor.result = nil }
                        }
                    }.monospacedDigit()
                } else { Text("导入后，在时间线上定位并设置入点和出点。").foregroundStyle(.secondary).frame(height: 50) }
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading).background(panel).disabled(busy)
        }
        .onChange(of: editor.analysisURL) { if $0 != nil { showDiscussion = true } }
        .frame(minWidth: 800, minHeight: 520)
        .background(Color.black).preferredColorScheme(.dark).tint(mint)
        .dropDestination(for: URL.self) { urls, _ in
            guard !busy, !urls.isEmpty else { return false }
            editor.ingest(urls); return true
        }

    }
}

@main enum JianJianEntry {
    @MainActor static func main() {
        let args = CommandLine.arguments
        if args.count == 6, args[1] == "--detect-promo",
           let start = Double(args[3]), let end = Double(args[4]) {
            PromoTrim.runWorker(source: URL(fileURLWithPath: args[2]), start: start, end: end,
                                output: URL(fileURLWithPath: args[5]))
        }
        JianJianApp.main()
    }
}

struct JianJianApp: App {
    var body: some Scene {
        Window(ProcessInfo.processInfo.environment["JIANJIAN_DEV_SESSION"] == nil ? "剪见" : "剪见 · 开发版", id: "editor") { Workspace() }.defaultSize(width: 1100, height: 710)
    }
}
