//
//  WAVHeaderPatcher.swift
//  Recorder
//

import Foundation

/// Keeps a half-finished recording playable.
///
/// `AVAudioFile` writes its header up front with the RIFF and data chunk sizes
/// left at zero, and only fills them in when it closes. If the app crashes or
/// is force quit, both stay at zero and every player reports a file of zero
/// seconds, even though all the audio is on disk.
///
/// This rewrites those two fields periodically from the file's real length on
/// disk, through a second file descriptor. It costs eight bytes per update and
/// never touches the audio. `AVAudioFile` still writes the correct values when
/// it closes normally, so this only matters when that never happens.
nonisolated final class WAVHeaderPatcher {
    private let handle: FileHandle
    private let dataChunkOffset: UInt64
    private let bytesPerFrame: UInt64

    /// Fails if the header is not on disk yet, or is not a WAV this understands.
    init?(url: URL, bytesPerFrame: UInt32) {
        guard bytesPerFrame > 0, let handle = try? FileHandle(forUpdating: url) else { return nil }
        guard let offset = Self.findDataChunk(in: handle) else {
            try? handle.close()
            return nil
        }
        self.handle = handle
        self.dataChunkOffset = offset
        self.bytesPerFrame = UInt64(bytesPerFrame)
    }

    func update() {
        guard let end = try? handle.seekToEnd() else { return }
        let audioStart = dataChunkOffset + 8
        guard end > audioStart else { return }

        // Only claim whole frames. A partly flushed frame would decode as noise.
        let audioBytes = ((end - audioStart) / bytesPerFrame) * bytesPerFrame
        guard audioBytes > 0, audioStart + audioBytes <= UInt64(UInt32.max) else { return }

        write(UInt32(audioBytes), at: dataChunkOffset + 4)
        write(UInt32(audioStart + audioBytes - 8), at: 4)
    }

    func close() {
        try? handle.close()
    }

    // MARK: Private

    /// Walks the chunk list and returns the offset of the "data" chunk header.
    private static func findDataChunk(in handle: FileHandle) -> UInt64? {
        guard let end = try? handle.seekToEnd(), end >= 12 else { return nil }
        try? handle.seek(toOffset: 0)
        guard let riff = try? handle.read(upToCount: 12), riff.count == 12 else { return nil }
        let head = [UInt8](riff)
        guard tag(head, 0) == "RIFF", tag(head, 8) == "WAVE" else { return nil }

        var position: UInt64 = 12
        while position + 8 <= end {
            try? handle.seek(toOffset: position)
            guard let raw = try? handle.read(upToCount: 8), raw.count == 8 else { return nil }
            let bytes = [UInt8](raw)
            if tag(bytes, 0) == "data" { return position }

            let size = UInt32(bytes[4])
                | UInt32(bytes[5]) << 8
                | UInt32(bytes[6]) << 16
                | UInt32(bytes[7]) << 24
            guard size > 0 else { return nil }
            // Chunks are padded to an even length.
            position += 8 + UInt64(size) + UInt64(size & 1)
        }
        return nil
    }

    private static func tag(_ bytes: [UInt8], _ offset: Int) -> String {
        String(decoding: bytes[offset..<(offset + 4)], as: UTF8.self)
    }

    private func write(_ value: UInt32, at offset: UInt64) {
        let little = value.littleEndian
        let bytes = withUnsafeBytes(of: little) { Data($0) }
        try? handle.seek(toOffset: offset)
        try? handle.write(contentsOf: bytes)
    }
}
