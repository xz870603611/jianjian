import Foundation
import CoreFoundation
import AVFoundation
import ClipCore

typealias Object = [String: Any]

struct InputError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

func fileURL(_ args: Object, _ key: String) throws -> URL {
    guard let path = args[key] as? String, path.hasPrefix("/"), !path.contains("\0") else {
        throw InputError("\(key) 需要本机绝对路径")
    }
    return URL(fileURLWithPath: path)
}

func seconds(_ args: Object, _ key: String) throws -> Double {
    guard let number = args[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
          number.doubleValue.isFinite else { throw InputError("\(key) 需要以秒为单位的数字") }
    return number.doubleValue
}

func tool(_ name: String, _ description: String, _ properties: [String: Object]) -> Object {
    ["name": name, "description": description, "inputSchema": [
        "type": "object", "properties": properties, "required": properties.keys.sorted(), "additionalProperties": false
    ] as Object]
}

let pathField: Object = ["type": "string", "description": "本地文件绝对路径"]
let timeField: Object = ["type": "number", "minimum": 0]
let catalog = [
    tool("video_info", "读取本地视频时长（秒）、显示尺寸及音轨数量。", ["source": pathField]),
    tool("export_clip", "按起止秒数剪辑本地视频，保留原声并导出至新的 MP4 路径。", [
        "source": pathField, "destination": pathField, "start": timeField, "end": timeField
    ])
]

func perform(_ name: String, _ args: Object) async throws -> String {
    let source = try fileURL(args, "source")
    let asset = AVURLAsset(url: source)
    guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw MediaError.invalid }
    let duration = try await asset.load(.duration).seconds
    if name == "video_info" {
        let size = try await video.load(.naturalSize)
        let transform = try await video.load(.preferredTransform)
        let rect = CGRect(origin: .zero, size: size).applying(transform)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        return "时长 \(duration) 秒，画面 \(Int(rect.width.rounded())) × \(Int(rect.height.rounded()))，音轨 \(tracks.count) 条。"
    }
    let destination = try fileURL(args, "destination")
    guard destination.pathExtension.lowercased() == "mp4" else { throw InputError("输出文件需要 .mp4 扩展名") }
    guard !FileManager.default.fileExists(atPath: destination.path) else { throw InputError("目标文件已存在，请使用新路径") }
    let range = try ClipRange(start: seconds(args, "start"), end: seconds(args, "end"))
    guard range.start >= 0, range.end > range.start, range.end <= duration else { throw InputError("时间范围须满足 0 ≤ start < end ≤ \(duration)") }
    try await exportClip(source: source, range: range, destination: destination, replaceExisting: false) { _ in }
    return "已导出 \(destination.path)"
}

func reply(_ id: Any, result: Object? = nil, error: (Int, String)? = nil) {
    var response: Object = ["jsonrpc": "2.0", "id": id]
    if let error { response["error"] = ["code": error.0, "message": error.1] as Object }
    else { response["result"] = result ?? [:] }
    if var data = try? JSONSerialization.data(withJSONObject: response) {
        data.append(10)
        FileHandle.standardOutput.write(data)
    }
}

@main struct Server {
    static func main() async {
        var negotiated = false
        var ready = false
        while let line = readLine() {
            let value: Any
            do { value = try JSONSerialization.jsonObject(with: Data(line.utf8), options: .fragmentsAllowed) }
            catch { reply(NSNull(), error: (-32700, "Parse error")); continue }
            guard let request = value as? Object, request["jsonrpc"] as? String == "2.0",
                  let method = request["method"] as? String else {
                reply(NSNull(), error: (-32600, "Invalid request")); continue
            }
            guard let id = request["id"] else {
                if method == "notifications/initialized" { ready = negotiated }
                continue
            }
            let params = request["params"] as? Object ?? [:]
            switch method {
            case "initialize":
                negotiated = true
                reply(id, result: ["protocolVersion": "2025-06-18", "capabilities": ["tools": Object()],
                                   "serverInfo": ["name": "jianjian", "version": "0.2.0"]])
            case "ping": reply(id)
            case _ where !ready: reply(id, error: (-32002, "Server not initialized"))
            case "tools/list": reply(id, result: ["tools": catalog])
            case "tools/call":
                guard let name = params["name"] as? String, catalog.contains(where: { $0["name"] as? String == name }),
                      let args = params["arguments"] as? Object else {
                    reply(id, error: (-32602, "Unknown tool or invalid arguments")); continue
                }
                do {
                    let message = try await perform(name, args)
                    reply(id, result: ["content": [["type": "text", "text": message]]])
                } catch {
                    reply(id, result: ["isError": true, "content": [["type": "text", "text": error.localizedDescription]]])
                }
            default: reply(id, error: (-32601, "Method not found"))
            }
        }
    }
}
