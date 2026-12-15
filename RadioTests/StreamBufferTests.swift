//
//  StreamBufferTests.swift
//  RadioTests
//
//  The rolling compressed-packet history behind rewind / skip-to-live: index ↔ time maths,
//  5-minute eviction that never pulls audio out from under the playhead, packing of reads,
//  reconnect gaps, and decoding from a point mid-buffer.
//

import AVFoundation
import AudioToolbox
import Foundation
import Testing
@testable import Radio

private let mp3Format: AudioStreamBasicDescription = {
    var asbd = AudioStreamBasicDescription()
    asbd.mSampleRate = 44_100
    asbd.mFormatID = kAudioFormatMPEGLayer3
    asbd.mFramesPerPacket = 1152
    asbd.mChannelsPerFrame = 2
    return asbd
}()

/// One 256 kbps MPEG-1 Layer III packet at 44.1 kHz.
private let packetSize = 836

private func makeBuffer() -> StreamBuffer {
    let buffer = StreamBuffer()
    buffer.setFormat(mp3Format)
    return buffer
}

/// Appends `seconds` of fake packets whose bytes are each packet's index mod 251.
private func append(seconds: Double, to buffer: StreamBuffer) {
    let count = Int(buffer.packets(forSeconds: seconds))
    for _ in 0..<count {
        let fill = UInt8(truncatingIfNeeded: buffer.endIndex % 251)
        var bytes = [UInt8](repeating: fill, count: packetSize)
        var description = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packetSize)
        )
        bytes.withUnsafeMutableBytes { raw in
            buffer.append(bytes: raw.baseAddress!, byteCount: UInt32(packetSize),
                          descriptions: &description, packetCount: 1)
        }
    }
}

@Suite("Stream buffer")
struct StreamBufferTests {

    @Test func packetsAndSecondsConvertExactly() {
        let buffer = makeBuffer()
        #expect(buffer.packets(forSeconds: 15) == 574)   // 15 × 44 100 / 1152
        #expect(abs(buffer.duration(from: 0, to: 574) - 15) < 0.02)
    }

    @Test func keepsARollingFiveMinutes() {
        let buffer = makeBuffer()
        append(seconds: 400, to: buffer)
        buffer.evict(keepingFrom: buffer.endIndex)
        let held = buffer.duration(from: buffer.startIndex, to: buffer.endIndex)
        #expect(held >= StreamBuffer.maxDuration)
        #expect(held < StreamBuffer.maxDuration + 1.1)   // within one chunk
    }

    @Test func fiveMinutesAt256kbpsIsAboutTenMegabytes() {
        let buffer = makeBuffer()
        append(seconds: 330, to: buffer)
        buffer.evict(keepingFrom: buffer.endIndex)
        #expect(buffer.byteCount < 10_200_000)
    }

    @Test func neverEvictsAudioThePlayheadHasNotReachedUntilTheHardLimit() {
        let buffer = makeBuffer()
        append(seconds: 310, to: buffer)
        let playhead = buffer.startIndex
        buffer.evict(keepingFrom: playhead)
        #expect(buffer.startIndex == playhead)

        append(seconds: 20, to: buffer)
        buffer.evict(keepingFrom: playhead)
        #expect(buffer.duration(from: buffer.startIndex, to: buffer.endIndex) <= StreamBuffer.hardLimit)
    }

    @Test func readsPackOffsetsAndStayInsideOneChunk() throws {
        let buffer = makeBuffer()
        append(seconds: 3, to: buffer)
        let batch = try #require(buffer.read(from: 3, maxCount: 5))
        #expect(batch.count == 5)
        #expect(batch.buffer.packetCount == 5)
        #expect(batch.buffer.byteLength == UInt32(5 * packetSize))
        let descriptions = try #require(batch.buffer.packetDescriptions)
        #expect(descriptions[0].mStartOffset == 0)
        #expect(descriptions[4].mStartOffset == Int64(4 * packetSize))
        let firstByte = batch.buffer.data.load(fromByteOffset: 0, as: UInt8.self)
        #expect(firstByte == 3)

        // Chunks are ~1 s (38 packets): a big read stops at the chunk boundary.
        let long = try #require(buffer.read(from: 30, maxCount: 100))
        #expect(long.endIndex == 38)
    }

    @Test func outOfRangeReadsReturnNil() {
        let buffer = makeBuffer()
        append(seconds: 1, to: buffer)
        #expect(buffer.read(from: buffer.endIndex, maxCount: 4) == nil)
        #expect(buffer.read(from: -1, maxCount: 4) == nil)
    }

    @Test func reconnectGapIsMarkedOnTheFirstPacketAfterIt() throws {
        let buffer = makeBuffer()
        append(seconds: 0.5, to: buffer)
        let gapIndex = buffer.endIndex
        buffer.markDiscontinuity()
        append(seconds: 0.5, to: buffer)

        #expect(try #require(buffer.read(from: gapIndex, maxCount: 4)).followsGap)
        #expect(try #require(buffer.read(from: gapIndex + 1, maxCount: 4)).followsGap == false)
        // A read just before the gap stops at it rather than decoding across.
        #expect(try #require(buffer.read(from: gapIndex - 2, maxCount: 10)).endIndex == gapIndex)
        #expect(buffer.hasGap(after: gapIndex - 2, through: gapIndex))
    }

    @Test func aDifferentFormatDiscardsHistoryButIndicesKeepCounting() {
        let buffer = makeBuffer()
        append(seconds: 2, to: buffer)
        let end = buffer.endIndex
        buffer.setFormat(mp3Format)   // same format — kept
        #expect(!buffer.isEmpty)

        var mono = mp3Format
        mono.mChannelsPerFrame = 1
        buffer.setFormat(mono)
        #expect(buffer.isEmpty)
        #expect(buffer.endIndex == end)
    }

    /// A rewind lands mid-buffer and restarts the decoder there — the audio must still decode.
    @Test func decodesFromAPointMidBuffer() throws {
        let stream = try bufferedFixture("tone")
        try #require(stream.endIndex > 40)
        let buffers = try decodeAll(stream, from: stream.startIndex + 20)
        let frames = buffers.reduce(0) { $0 + Int($1.frameLength) }
        #expect(frames > 15_000)
        #expect(peak(of: buffers) > 0.01)
        #expect(peak(of: buffers).isFinite)
    }
}
