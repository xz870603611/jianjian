import SwiftUI

struct DraftTimeline: View {
    @ObservedObject var draft: EditDraft
    @State private var zoom = 1.0
    @State private var original: TimelinePiece?
    @State private var edge = 0

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("时间线").bold()
                Button("撤销") { draft.undo() }.disabled(draft.history.isEmpty)
                Button("分割") { draft.split() }
                    .disabled(!(draft.active.map { draft.position > $0.start + 0.05 && draft.position < $0.end - 0.05 } ?? false))
                Button("删除") { draft.remove() }.disabled(draft.active == nil)
                if draft.active?.kind == .video {
                    Button("删除并收拢") { draft.rippleDelete() }
                        .disabled(draft.pieces.filter { $0.kind == .video }.count < 2)
                        .help("同步剪去所有轨道中这段时间的内容")
                }
                Spacer()
                Image(systemName: "minus.magnifyingglass")
                Slider(value: $zoom, in: 1...6).frame(width: 120)
                Image(systemName: "plus.magnifyingglass")
            }.controlSize(.small)
            HStack(spacing: 8) {
                VStack(spacing: 3) {
                    Text("时间").frame(height: 18)
                    ForEach(Lane.allCases, id: \.self) { lane in
                        Text(lane.name).frame(height: lane == .video ? 37 : 22)
                    }
                }.font(.caption).foregroundStyle(.secondary).frame(width: 39)
                GeometryReader { proxy in
                    ScrollView(.horizontal) {
                        let width = proxy.size.width * zoom
                        let unit = width / draft.duration
                        VStack(spacing: 3) {
                            ruler(width, unit: unit)
                            ForEach(Lane.allCases, id: \.self) { lane in
                                ZStack(alignment: .leading) {
                                    Rectangle().fill(Color.white.opacity(0.045))
                                        .gesture(scrub(unit))
                                    ForEach(draft.pieces.filter { $0.kind == lane }) { piece in
                                        block(piece, unit: unit)
                                    }
                                }.frame(width: width, height: lane == .video ? 37 : 22)
                            }
                        }
                        .coordinateSpace(name: "draftTime")
                        .overlay(alignment: .leading) {
                            Rectangle().fill(.white).frame(width: 1.5)
                                .offset(x: draft.position * unit).allowsHitTesting(false)
                        }
                    }
                }
            }.frame(height: 222)
        }
    }

    private func scrub(_ unit: Double) -> some Gesture {
        DragGesture(minimumDistance: 0).onChanged { value in draft.seek(value.location.x / unit) }
    }

    private func ruler(_ width: Double, unit: Double) -> some View {
        let step = max(1, Int(68 / unit) + 1)
        return ZStack(alignment: .leading) {
            Color.clear
            ForEach(Array(stride(from: 0, to: Int(draft.duration) + 1, by: step)), id: \.self) { second in
                Text(String(format: "%02d:%02d", second / 60, second % 60))
                    .font(.caption2.monospacedDigit()).offset(x: Double(second) * unit)
            }
        }.frame(width: width, height: 18).clipped().contentShape(Rectangle()).gesture(scrub(unit))
    }

    private func block(_ piece: TimelinePiece, unit: Double) -> some View {
        let width = max(2, piece.length * unit - 1)
        let height: CGFloat = piece.kind == .video ? 37 : 22
        let selected = draft.selected == piece.id
        return ZStack(alignment: .leading) {
            piece.kind.color.opacity(selected ? 0.52 : 0.26)
            if piece.kind == .video && !draft.frames.isEmpty {
                let count = max(1, Int(ceil(width / 66)))
                HStack(spacing: 0) {
                    ForEach(0..<count, id: \.self) { i in
                        let time = piece.source + Double(i) * piece.length / Double(count)
                        let index = min(draft.frames.count - 1, Int(time / draft.duration * 24))
                        Image(nsImage: draft.frames[index]).resizable().scaledToFill()
                            .frame(width: width / Double(count), height: height).clipped()
                    }
                }
            } else if piece.kind == .voice {
                WaveformView(waveform: draft.waveform, color: .mint)
                    .frame(width: unit * draft.duration, height: height).offset(x: -piece.source * unit)
            } else {
                Text(piece.text).font(.caption).lineLimit(1).padding(.horizontal, 6)
            }
        }.frame(width: width, height: height, alignment: .leading).clipped().cornerRadius(3)
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: 3).strokeBorder(.white, lineWidth: 1.5)
                HStack {
                    Rectangle().frame(width: 4)
                    Spacer(minLength: 0)
                    Rectangle().frame(width: 4)
                }.foregroundStyle(.white).padding(.vertical, 4)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { draft.select(piece) }
        .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .named("draftTime")).onChanged { value in
            if original == nil {
                original = piece
                draft.select(piece)
                draft.seek(draft.position)
                draft.checkpoint()
                let handle = min(9, width / 4)
                let localX = value.startLocation.x - piece.start * unit
                edge = localX < handle ? -1 : (localX > width - handle ? 1 : 0)
            }
            guard let start = original else { return }
            let siblings = draft.pieces.filter { $0.kind == start.kind && $0.id != start.id }
            let left = siblings.filter { $0.end <= start.start + 0.0001 }.map(\.end).max() ?? 0
            let right = siblings.filter { $0.start >= start.end - 0.0001 }.map(\.start).min() ?? draft.duration
            let delta = value.translation.width / unit
            var moved = start
            let media = start.kind.isAudio || start.kind == .video || start.kind == .sticker
            if edge < 0 {
                let earliest = media ? max(left, start.start - start.source) : left
                moved.start = min(start.end - min(0.05, start.length), max(earliest, start.start + delta))
                if media { moved.source = max(0, start.source + moved.start - start.start) }
            } else if edge > 0 {
                let latest = media ? min(right, start.start + draft.duration - start.source) : right
                moved.end = max(start.start + min(0.05, start.length), min(latest, start.end + delta))
            } else {
                moved.start = max(left, min(right - start.length, start.start + delta))
                moved.end = moved.start + start.length
            }
            draft.replace(moved)
        }.onEnded { _ in
            original = nil
            draft.refresh()
        })
        .offset(x: piece.start * unit)
        .help("拖动片段移动，拖动左右边缘裁剪")
    }
}
