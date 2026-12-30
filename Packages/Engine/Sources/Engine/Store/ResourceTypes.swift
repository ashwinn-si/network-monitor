import Core
import Foundation

extension ResourceType {
    static func from(mime: String?, path: String) -> ResourceType {
        guard let mime, !mime.isEmpty else { return .other }
        switch mime {
        case "application/json", "text/json", "application/x-ndjson", "application/manifest+json": return .json
        case "text/html", "application/xhtml+xml": return .html
        case "text/css": return .css
        case "text/javascript", "application/javascript", "application/x-javascript", "application/ecmascript", "text/ecmascript": return .js
        case "application/xml", "text/xml", "application/x-www-form-urlencoded", "application/graphql": return .text
        case "application/vnd.ms-fontobject", "application/font-woff", "application/x-font-ttf", "application/x-font-woff": return .font
        case "application/vnd.apple.mpegurl", "application/x-mpegurl", "application/dash+xml": return .media
        case "application/octet-stream": return fromExtension(path) ?? .binary
        default: break
        }
        if mime.hasSuffix("+json") { return .json }
        if mime.hasPrefix("image/") { return .image }
        if mime.hasPrefix("font/") { return .font }
        if mime.hasPrefix("video/") || mime.hasPrefix("audio/") { return .media }
        if mime.hasPrefix("text/") || mime.hasSuffix("+xml") { return .text }
        if mime.hasPrefix("application/") { return .binary }
        return .other
    }

    private static func fromExtension(_ path: String) -> ResourceType? {
        let name = path.prefix { $0 != "?" && $0 != "#" }
        switch name.split(separator: ".").last?.lowercased() {
        case "woff", "woff2", "ttf", "otf", "eot": return .font
        case "mp4", "webm", "mp3", "m4a", "ts", "m4s", "mov": return .media
        case "png", "jpg", "jpeg", "gif", "webp", "avif": return .image
        default: return nil
        }
    }
}
