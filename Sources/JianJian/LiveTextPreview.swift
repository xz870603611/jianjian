import SwiftUI

struct TextLayout: Codable {
    var x = 0.0
    var y = 0.0
    var scale = 1.0
    var rotation: Double?
    var opacity: Double?
    var fontName: String?
    var animated: Bool?
    var stroke: Double?
    var angle: Double {
        get { rotation ?? 0 }
        set { rotation = newValue }
    }
    var alpha: Double {
        get { opacity ?? 1 }
        set { opacity = newValue }
    }
    var font: String {
        get { fontName ?? "Heiti SC" }
        set { fontName = newValue }
    }
    var playback: Bool {
        get { animated ?? true }
        set { animated = newValue }
    }
    var border: Double {
        get { stroke ?? 1 }
        set { stroke = newValue }
    }

    func margins(width: CGFloat, height: CGFloat, zoom: CGFloat, title: Bool) -> CGSize {
        let radians: CGFloat = abs(angle) * CGFloat.pi / 180
        let rotatedWidth = width * cos(radians) + height * sin(radians)
        let rotatedHeight = height * cos(radians) + width * sin(radians)
        let factor: CGFloat = title ? 0.53 : 0.5
        return CGSize(width: max(0, 920 - rotatedWidth * zoom * factor),
                      height: max(0, 480 - rotatedHeight * zoom / 2))
    }

    static func load(_ key: String) -> Self {
        guard let data = UserDefaults.standard.data(forKey: key),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value
    }

    func save(_ key: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: key)
    }
}

struct LiveTextPreview: View {
    @State private var dragStart: CGPoint?
    @State private var pinchStart: Double?
    let item: DiscussionClip
    let name: String
    let title: Bool
    let position: Double
    let playing: Bool
    @Binding var layout: TextLayout
    var editable = true
    var onSelect: (() -> Void)?
    var onEdit: (() -> Void)?
    @AppStorage("titleRGB") private var titleColor = 0xFFE600
    @AppStorage("subtitleRGB") private var subtitleColor = 0xFFFFFF
    @AppStorage("titleStyle") private var titleStyle = UserDefaults.standard.string(forKey: "textStyle") ?? "comic"
    @AppStorage("subtitleStyle") private var subtitleStyle = UserDefaults.standard.string(forKey: "textStyle") ?? "comic"

    private var lines: [String] {
        if title {
            let text = item.title(for: name)
            let parts = text.split(separator: "，", maxSplits: 1).map(String.init)
            if parts.count == 2 && parts.allSatisfy({ $0.count <= 18 }) { return parts }
            if text.count <= 13 { return [text] }
            let count = text.count > 34 ? 3 : 2
            let width = (text.count + count - 1) / count
            return stride(from: 0, to: text.count, by: width).map { String(text.dropFirst($0).prefix(width)) }
        }
        let rows = item.forRender.captions ?? []
        if let row = rows.first(where: { $0.start <= position && position < $0.end }) {
            return [phrase(row)]
        }
        return playing ? [] : [rows.first.map(phrase) ?? String(item.quote.prefix(16))]
    }

    private func phrase(_ row: DiscussionClip.Caption) -> String {
        let chunks = row.text.split { "，,。！？!?；;".contains($0) }
        let total = chunks.reduce(0) { $0 + $1.count }
        let fraction = (position - row.start) / max(0.001, row.end - row.start)
        var offset = fraction >= 0 && fraction < 1 ? Int(fraction * Double(total)) : 0
        for chunk in chunks {
            if offset < chunk.count {
                let count = (chunk.count + 15) / 16
                let width = (chunk.count + count - 1) / count
                return String(chunk.dropFirst(offset / width * width).prefix(width))
            }
            offset -= chunk.count
        }
        return String(row.text.prefix(16))
    }

    var body: some View {
        let rows = lines
        let limit: CGFloat = title ? (rows.count == 3 ? 135 : 190) : 60
        let sizes = rows.map { min(limit, floor(1640 / CGFloat(max(1, $0.count)))) }
        let width = zip(rows, sizes).map { CGFloat($0.0.count) * $0.1 }.max() ?? 0
        let height = sizes.reduce(0, +) + CGFloat(max(0, rows.count - 1)) * 44
        let maximum = min(2, (title ? 1690 : 1810) / max(1, width), 900 / max(1, height))
        let zoom = min(layout.scale, maximum)
        let margins = layout.margins(width: width, height: height, zoom: zoom, title: title)
        let marginX = margins.width
        let marginY = margins.height
        let home = title ? -450 + height / 2 : 402
        let x = min(marginX, max(-marginX, layout.x))
        let y = min(marginY, max(-marginY, home + layout.y))
        GeometryReader { proxy in
            let fit = min(proxy.size.width / 1920, proxy.size.height / 1080)
            artwork(rows, sizes: sizes, height: height, zoom: zoom, x: x, y: y)
                .allowsHitTesting(false)
            if !rows.isEmpty && fit > 0 {
                let boxWidth = max(44, width * zoom * fit + 16)
                let boxHeight = max(32, height * zoom * fit + 12)
                Rectangle().stroke(editable ? Color.mint : .clear, lineWidth: 1)
                    .frame(width: boxWidth, height: boxHeight)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { onEdit?() }
                    .onTapGesture { onSelect?() }
                    .gesture(DragGesture(coordinateSpace: .global).onChanged { value in
                        guard editable else { return }
                        let start = dragStart ?? CGPoint(x: x, y: y)
                        dragStart = start
                        let target = start.x + value.translation.width / fit
                        layout.x = abs(target) < 10 ? 0 : min(marginX, max(-marginX, target))
                        layout.y = min(marginY, max(-marginY, start.y + value.translation.height / fit)) - home
                    }.onEnded { _ in dragStart = nil })
                    .position(x: proxy.size.width / 2 + x * fit, y: proxy.size.height / 2 + y * fit)
                    .help("拖动文字调整位置，双指捏合缩放")
                if editable {
                    handles(center: CGPoint(x: proxy.size.width / 2 + x * fit, y: proxy.size.height / 2 + y * fit),
                            box: CGSize(width: boxWidth, height: boxHeight), zoom: zoom, maximum: maximum)
                    if dragStart != nil && x == 0 {
                        Rectangle().fill(.mint).frame(width: 1, height: 1080 * fit)
                            .position(x: proxy.size.width / 2, y: proxy.size.height / 2).allowsHitTesting(false)
                    }
                }
            }
            if onSelect == nil {
                HStack(spacing: 8) {
                    Image(systemName: "textformat.size")
                    Slider(value: Binding(get: { zoom }, set: { layout.scale = $0 }), in: 0.4...maximum)
                        .frame(width: 100).accessibilityLabel("文字缩放")
                    Text("\(Int((zoom * 100).rounded()))%").monospacedDigit()
                    Button("复位") { layout = TextLayout() }
                }
                .controlSize(.small).padding(6).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 7))
                .position(x: proxy.size.width / 2, y: y < 0 ? proxy.size.height - 21 : 21)
            }
        }
        .simultaneousGesture(MagnificationGesture().onChanged { factor in
            guard editable else { return }
            let start = pinchStart ?? zoom
            pinchStart = start
            layout.scale = min(maximum, max(0.4, start * factor))
        }.onEnded { _ in pinchStart = nil })
    }

    private func handles(center: CGPoint, box: CGSize, zoom: Double, maximum: Double) -> some View {
        ForEach(0..<4, id: \.self) { corner in
            let dx: CGFloat = corner % 2 == 0 ? -1 : 1
            let dy: CGFloat = corner < 2 ? -1 : 1
            let x = center.x + dx * box.width / 2
            let y = center.y + dy * box.height / 2
            Circle().fill(.white).frame(width: 9, height: 9).padding(5)
                .contentShape(Rectangle())
                .gesture(DragGesture(coordinateSpace: .global).onChanged { value in
                    let initial = pinchStart ?? zoom
                    pinchStart = initial
                    let delta = dx * value.translation.width + dy * value.translation.height
                    let ratio = 2 * delta / max(1, box.width + box.height - 28)
                    layout.scale = min(maximum, max(0.4, initial + zoom * ratio))
                }.onEnded { _ in pinchStart = nil })
                .position(x: x, y: y)
        }
    }

    private func artwork(_ rows: [String], sizes: [CGFloat], height: CGFloat,
                         zoom: CGFloat, x: CGFloat, y: CGFloat) -> some View {
        let rgb = title ? titleColor : subtitleColor
        let color = Color(red: Double(rgb >> 16 & 255) / 255,
                          green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255)
        let style = title ? titleStyle : subtitleStyle
        return Canvas { context, size in
            let scale = min(size.width / 1920, size.height / 1080)
            guard scale > 0 else { return }
            context.translateBy(x: size.width / 2, y: size.height / 2)
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: x, y: y)
            context.scaleBy(x: zoom, y: zoom)
            context.rotate(by: .degrees(layout.angle))
            context.opacity = layout.alpha
            var cursor = -height / 2
            for (line, fontSize) in zip(rows, sizes) where !line.isEmpty {
                cursor += fontSize / 2
                var layer = context
                layer.translateBy(x: 0, y: cursor)
                if style == "comic" { layer.rotate(by: .degrees(-2)) }
                let text = Text(verbatim: line).font(.custom(layout.font, size: fontSize).weight(.heavy))
                let border: CGFloat = (title ? 9 : 5) * layout.border
                func stroke(_ color: Color, radius: CGFloat, shift: CGFloat = 0) {
                    let ink = text.foregroundColor(color)
                    for step in 0..<12 {
                        let angle = CGFloat(step) * .pi / 6
                        layer.draw(ink, at: CGPoint(x: shift + radius * cos(angle), y: radius * sin(angle)))
                    }
                }
                switch style {
                case "offset":
                    stroke(.cyan, radius: border, shift: -border * 1.3)
                    stroke(.pink, radius: border, shift: border * 1.3)
                case "comic":
                    stroke(.black, radius: border * 2)
                    stroke(.white, radius: border * 1.5)
                case "glow", "halo":
                    var glow = layer
                    glow.addFilter(.blur(radius: border * 1.8))
                    glow.draw(text.foregroundColor(color), at: .zero)
                default: break
                }
                stroke(.black, radius: style == "halo" ? border * 1.55 : border)
                layer.draw(text.foregroundColor(color), at: .zero)
                cursor += fontSize / 2 + 44
            }
        }
    }
}
