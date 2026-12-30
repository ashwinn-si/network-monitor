import Compression
import Core
import Foundation

/// Undoes Content-Encoding for display. The bytes on the wire are never touched.
enum BodyDecoder {
    /// Output beyond this is not even counted, so a decompression bomb costs little.
    static let countLimit = 64 * 1024 * 1024

    struct Result: Equatable {
        var data: Data
        var size: Int
        var truncated: Bool
    }

    /// Nil when an encoding is unknown (such as zstd) or the data is corrupt from the start.
    static func decode(_ data: Data, encodings: [String], cut: Bool, keep: Int) -> Result? {
        var current = Result(data: data, size: data.count, truncated: cut)
        for encoding in encodings.reversed() where encoding != "identity" {
            guard let next = decodeOne(current.data, encoding, keep: keep) else { return nil }
            current = Result(data: next.data, size: next.size, truncated: next.truncated || current.truncated)
        }
        return current
    }

    private static func decodeOne(_ data: Data, _ encoding: String, keep: Int) -> Result? {
        switch encoding {
        case "gzip", "x-gzip": return zlib(data, .gzipOrZlib, keep)
        // Some servers send raw deflate instead of zlib.
        case "deflate": return zlib(data, .gzipOrZlib, keep) ?? zlib(data, .raw, keep)
        case "br": return brotli(data, keep)
        default: return nil
        }
    }

    private struct Collector {
        let keep: Int
        var data = Data()
        var size = 0
        mutating func add(_ bytes: UnsafeRawBufferPointer) -> Bool {
            size += bytes.count
            let room = keep - data.count
            if room > 0 { data.append(contentsOf: bytes.prefix(room)) }
            return size < BodyDecoder.countLimit
        }
        func result(complete: Bool) -> Result? {
            if size == 0 && !complete { return nil }
            return Result(data: data, size: size, truncated: !complete || size > data.count)
        }
    }

    private static func zlib(_ data: Data, _ format: Inflater.Format, _ keep: Int) -> Result? {
        if data.isEmpty { return Result(data: data, size: 0, truncated: false) }
        let inflater = Inflater(format)
        var collector = Collector(keep: keep)
        let outcome = inflater.push(data) { collector.add($0) }
        return collector.result(complete: outcome == .finished)
    }

    private static func brotli(_ data: Data, _ keep: Int) -> Result? {
        if data.isEmpty { return Result(data: data, size: 0, truncated: false) }
        var collector = Collector(keep: keep)
        let capacity = 64 * 1024
        let output = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { output.deallocate() }
        return data.withUnsafeBytes { raw -> Result? in
            let source = raw.bindMemory(to: UInt8.self).baseAddress!
            var stream = compression_stream(dst_ptr: output, dst_size: capacity, src_ptr: source, src_size: raw.count, state: nil)
            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_BROTLI) == COMPRESSION_STATUS_OK else { return nil }
            defer { compression_stream_destroy(&stream) }
            stream.src_ptr = source
            stream.src_size = raw.count
            while true {
                stream.dst_ptr = output
                stream.dst_size = capacity
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let count = capacity - stream.dst_size
                let more = count == 0 || collector.add(UnsafeRawBufferPointer(start: output, count: count))
                if status == COMPRESSION_STATUS_END { return collector.result(complete: true) }
                if status != COMPRESSION_STATUS_OK || !more || count == 0 { return collector.result(complete: false) }
            }
        }
    }
}
