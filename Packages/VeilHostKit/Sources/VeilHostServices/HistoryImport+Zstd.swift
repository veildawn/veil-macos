import Foundation
import libzstd

extension HistoryImporter {
    /// Decode one bounded chunk at a time, including concatenated frames.
    static func readTranscript(_ file: FileHandle, compressed: Bool, consume: (Data) throws -> Void) throws {
        guard compressed else {
            while let data = try file.read(upToCount: 1 << 20), !data.isEmpty {
                try consume(data)
            }
            return
        }
        guard let stream = ZSTD_createDStream() else { throw CocoaError(.fileReadUnknown) }
        defer { ZSTD_freeDStream(stream) }
        guard ZSTD_isError(ZSTD_DCtx_setParameter(stream, ZSTD_d_windowLogMax, 26)) == 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var remaining = 1
        var budget = 1 << 30
        var buffer = Data(count: ZSTD_DStreamOutSize())
        while let data = try file.read(upToCount: ZSTD_DStreamInSize()), !data.isEmpty {
            try data.withUnsafeBytes { bytes in
                var input = ZSTD_inBuffer(src: bytes.baseAddress, size: bytes.count, pos: 0)
                while input.pos < input.size {
                    let count = buffer.withUnsafeMutableBytes { out in
                        var output = ZSTD_outBuffer(dst: out.baseAddress, size: out.count, pos: 0)
                        remaining = ZSTD_decompressStream(stream, &output, &input)
                        return output.pos
                    }
                    budget -= count
                    guard ZSTD_isError(remaining) == 0, budget >= 0 else { throw CocoaError(.fileReadCorruptFile) }
                    try consume(buffer.prefix(count))
                }
            }
        }
        guard remaining == 0 else { throw CocoaError(.fileReadCorruptFile) }
    }
}
