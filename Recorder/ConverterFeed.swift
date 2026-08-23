//
//  ConverterFeed.swift
//  Recorder
//

import AVFoundation

/// Offers one buffer to `AVAudioConverter`, then reports the input as dry.
///
/// `AVAudioConverter`'s pull API is the only one that does sample rate
/// conversion, and it wants a block that supplies input on demand. The block is
/// typed `@Sendable`, but the converter calls it synchronously on the calling
/// thread, so holding a buffer and a flag here is safe.
nonisolated final class SingleBufferFeed: @unchecked Sendable {
    private let buffer: AVAudioPCMBuffer
    private var supplied = false

    init(_ buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        if supplied {
            status.pointee = .noDataNow
            return nil
        }
        supplied = true
        status.pointee = .haveData
        return buffer
    }
}
