import Foundation
import zlib

/// Streaming zlib decoder: gzip, zlib or raw deflate.
final class Inflater {
    enum Format { case gzipOrZlib, raw }
    enum Outcome { case needsInput, finished, failed }

    private var stream = z_stream()
    private let ready: Bool
    private var output = [UInt8](repeating: 0, count: 64 * 1024)

    init(_ format: Format) {
        let bits: Int32 = format == .raw ? -15 : 47
        ready = inflateInit2_(&stream, bits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
    }

    deinit { if ready { inflateEnd(&stream) } }

    func reset() { if ready { inflateReset(&stream) } }

    /// Decodes `input`; `sink` returns false to stop early (reported as failed).
    func push(_ input: some ContiguousBytes, sink: (UnsafeRawBufferPointer) -> Bool) -> Outcome {
        guard ready else { return .failed }
        return input.withUnsafeBytes { raw -> Outcome in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress, raw.count > 0 else { return .needsInput }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(raw.count)
            defer { stream.next_in = nil; stream.avail_in = 0 }
            while true {
                var status: Int32 = Z_OK
                let more = output.withUnsafeMutableBufferPointer { buffer -> Bool in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = uInt(buffer.count)
                    status = inflate(&stream, Z_SYNC_FLUSH)
                    let count = buffer.count - Int(stream.avail_out)
                    return count == 0 || sink(UnsafeRawBufferPointer(start: buffer.baseAddress, count: count))
                }
                if !more { return .failed }
                switch status {
                case Z_STREAM_END: return .finished
                case Z_OK: if stream.avail_in == 0 && stream.avail_out > 0 { return .needsInput }
                case Z_BUF_ERROR: return .needsInput
                default: return .failed
                }
            }
        }
    }
}
