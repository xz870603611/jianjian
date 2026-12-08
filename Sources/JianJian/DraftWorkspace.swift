import SwiftUI
import AVKit

struct DraftWorkspace: View, TextStyleControls {
    @ObservedObject var editor: Editor
    @ObservedObject var draft: EditDraft
    @AppStorage("titleRGB") private var titleColor = 0xFFE600
    @AppStorage("subtitleRGB") private var subtitleColor = 0xFFFFFF
    @AppStorage("titleStyle") private var titleStyle = UserDefaults.standard.string(forKey: "textStyle") ?? "comic"
    @AppStorage("subtitleStyle") private var subtitleStyle = UserDefaults.standard.string(forKey: "textStyle") ?? "comic"
    @FocusState private var typing: Bool
    @State private var closing = false
    @State private var tab = 0
    private let panel = Color(white: 0.12)

    private func render(_ preview: Bool) {
        let appearance = TextAppearance(titleColor: titleColor, subtitleColor: subtitleColor,
                                        titleStyle: titleStyle, subtitleStyle: subtitleStyle,
                                        titleLayout: editor.titleLayout, subtitleLayout: editor.subtitleLayout)
        editor.renderDraft(draft, appearance: appearance, preview: preview)
    }

    var body: some View {
        VStack(spacing: 1) {
            HStack(spacing: 12) {
                Button("返回素材") { closing = true }.disabled(editor.analysisURL != nil)
                Text("剪见  /  AI 草稿").font(.headline)
                Spacer()
                if editor.analysisURL != nil {
                    ProgressView().controlSize(.small)
                    Text(editor.analysisStatus)
                    Button("取消") { editor.cancelAnalysis() }
                } else {
                    if let url = editor.result {
                        Button("查看文件") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    }
                    Button("预览成片") { render(true) }
                    Button("导出 MP4…") { render(false) }.buttonStyle(.borderedProminent)
                }
            }.padding(12).background(panel)
            HStack(spacing: 1) {
                library.frame(width: 206).background(panel)
                monitor.background(panel)
                inspector.frame(width: 250).background(panel)
            }.disabled(editor.analysisURL != nil)
            DraftTimeline(draft: draft).padding(12).background(panel).disabled(editor.analysisURL != nil)
        }
        .frame(minWidth: 960, minHeight: 680).background(Color.black)
        .task { await draft.loadMedia() }
        .onChange(of: draft.pieces) { _ in editor.result = nil }
        .confirmationDialog("关闭当前草稿？", isPresented: $closing, titleVisibility: .visible) {
            Button("关闭并返回素材", role: .destructive) { draft.player.pause(); editor.draft = nil }
            Button("取消", role: .cancel) {}
        } message: { Text("关闭后将清除这份临时草稿，已导出的视频会保留。") }
        .alert("草稿", isPresented: Binding(get: { draft.failure != nil }, set: { if !$0 { draft.failure = nil } })) {
            Button("好") { draft.failure = nil }
        } message: { Text(draft.failure ?? "") }
    }

    private var library: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("草稿内容", selection: $tab) {
                Text("素材").tag(0)
                Text("字幕").tag(1)
                Text("音频").tag(2)
            }.labelsHidden().pickerStyle(.segmented)
            if tab == 0 {
                if let image = draft.frames.first {
                    Image(nsImage: image).resizable().aspectRatio(16/9, contentMode: .fit).cornerRadius(5)
                }
                Text(draft.source.lastPathComponent).lineLimit(2).font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(spacing: 5) {
                    ForEach(draft.pieces.sorted { $0.start < $1.start }) { piece in
                        if tab == 0 ? (!piece.kind.isAudio && piece.kind != .subtitle) : (tab == 1 ? piece.kind == .subtitle : piece.kind.isAudio) {
                            Button {
                                draft.select(piece)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(piece.kind.name + "  " + stamp(piece.start)).font(.caption.monospacedDigit()).foregroundStyle(piece.kind.color)
                                    Text(piece.text).lineLimit(2)
                                }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.white.opacity(draft.selected == piece.id ? 0.14 : 0.04)).cornerRadius(5)
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
        }.padding(12)
    }

    private var monitor: some View {
        VStack(spacing: 0) {
            HStack {
                Text("播放器").font(.headline)
                Spacer()
                Text("16:9").foregroundStyle(.secondary)
            }.padding(12)
            ZStack {
                Color.black
                Monitor(player: draft.player)
                    .aspectRatio(16/9, contentMode: .fit)
                    .overlay {
                        ForEach(draft.pieces) { piece in
                            if piece.start <= draft.position && draft.position < piece.end {
                                if piece.kind.isText { textLayer(piece) }
                                if piece.kind == .sticker, let image = draft.stickers[piece.group] {
                                    Image(nsImage: image).resizable().scaledToFit().allowsHitTesting(false)
                                }
                            }
                        }
                    }
            }.clipped()
            HStack {
                Button { draft.toggle() } label: { Image(systemName: draft.playing ? "pause.fill" : "play.fill") }
                    .keyboardShortcut(.space, modifiers: [])
                Text(stamp(draft.position)).foregroundStyle(.mint)
                Text("/ " + stamp(draft.end)).foregroundStyle(.secondary)
                Spacer()
            }.monospacedDigit().padding(10)
        }
    }

    private func textLayer(_ piece: TimelinePiece) -> some View {
        let title = piece.kind == .title
        let row = DiscussionClip.Caption(start: piece.start, end: piece.end, text: piece.text)
        let item = DiscussionClip(parts: nil, captions: [row], start: piece.start, end: piece.end,
                                  editedTitle: piece.text, question: piece.text, reason: "", quote: piece.text)
        return LiveTextPreview(item: item, name: "", title: title, position: draft.position,
                               playing: draft.playing, layout: title ? $editor.titleLayout : $editor.subtitleLayout,
                               editable: draft.selected == piece.id && !draft.playing,
                               onSelect: { draft.select(piece) },
                               onEdit: { draft.seek(draft.position); draft.select(piece); typing = true })
    }

    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let piece = draft.active {
                    Text(piece.kind.name + "属性").font(.headline)
                    Divider()
                    if piece.kind.isText {
                        TextField("输入文字", text: Binding(get: { draft.active?.text ?? "" }, set: { value in
                            guard var current = draft.active else { return }
                            draft.checkpoint()
                            current.text = value
                            draft.replace(current)
                        }), axis: .vertical).lineLimit(2...6).focused($typing)
                        if piece.kind == .title {
                            Text("修改画面标题会保留已生成的口播。").font(.caption).foregroundStyle(.secondary)
                            textSettings($titleStyle, $titleColor, $editor.titleLayout)
                        } else {
                            textSettings($subtitleStyle, $subtitleColor, $editor.subtitleLayout)
                        }
                        Divider()
                    }
                    if piece.kind.isAudio {
                        Text("音量  " + String(Int(piece.volume * 100)) + "%")
                        Slider(value: Binding(get: { piece.volume }, set: { value in
                            var updated = piece
                            updated.volume = value
                            draft.replace(updated)
                        }), in: 0...2, onEditingChanged: { began in
                            if began { draft.checkpoint() } else { draft.refresh() }
                        })
                    }
                    HStack { Text("开始"); Spacer(); Text(stamp(piece.start)) }
                    HStack { Text("时长"); Spacer(); Text(stamp(piece.length)) }
                    Divider()
                    Button("删除选中片段", role: .destructive) { draft.remove() }
                } else {
                    Text("在时间线上选择片段").foregroundStyle(.secondary)
                }
            }.monospacedDigit().padding(14).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func textSettings(_ style: Binding<String>, _ rgb: Binding<Int>, _ layout: Binding<TextLayout>) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            stylePicker("艺术字", selection: style)
            Picker("字体", selection: layout.font) {
                Text("黑体").tag("Heiti SC")
                Text("苹方").tag("PingFang SC")
                Text("宋体").tag("Songti SC")
                Text("楷体").tag("Kaiti SC")
            }
            ColorPicker("颜色", selection: colorBinding(rgb), supportsOpacity: false)
            Toggle("文字动效", isOn: layout.playback)
            HStack {
                Text("缩放")
                Spacer()
                Text("\(Int(layout.wrappedValue.scale * 100))%")
                Button("复位") { layout.wrappedValue = TextLayout() }
            }
            Slider(value: layout.scale, in: 0.4...2)
            HStack {
                Text("描边")
                Slider(value: layout.border, in: 0.5...2)
            }
            HStack {
                Text("旋转")
                Slider(value: layout.angle, in: -15...15, step: 1)
                Text("\(Int(layout.wrappedValue.angle))°")
            }
            HStack {
                Text("不透明度")
                Slider(value: layout.alpha, in: 0.1...1)
                Text("\(Int(layout.wrappedValue.alpha * 100))%")
            }
            Text("同类文字共用样式与位置").font(.caption).foregroundStyle(.secondary)
        }
    }
}
