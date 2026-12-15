//
//  LiveStreamEngineTests.swift
//  RadioTests
//
//  The app decodes and plays NTS's MP3 streams itself (so the now-playing bars can show the
//  real audio). These cover the decode path and the spectrum analysis against fixtures —
//  a 440 Hz tone and digital silence — without touching the network or an audio device.
//

import AVFoundation
import Accelerate
import Foundation
import Testing
@testable import Radio

private final class BundleToken {}

func fixture(_ name: String) throws -> Data {
    let url = try #require(Bundle(for: BundleToken.self).url(forResource: name, withExtension: "mp3"))
    return try Data(contentsOf: url)
}

/// Feeds `data` to a parser in `chunkSize` pieces, then decodes everything it buffered — the
/// same parse → `StreamBuffer` → decode path the engine uses at the live edge.
func decode(_ data: Data, chunkSize: Int) throws -> [AVAudioPCMBuffer] {
    let stream = StreamBuffer()
    let parser = MP3StreamParser(buffer: stream)
    var offset = data.startIndex
    while offset < data.endIndex {
        let end = min(offset + chunkSize, data.endIndex)
        try parser.parse(data[offset..<end])
        offset = end
    }
    return try decodeAll(stream)
}

func decodeAll(_ stream: StreamBuffer, from start: Int64? = nil) throws -> [AVAudioPCMBuffer] {
    guard let inputFormat = stream.inputFormat,
          let decoder = MP3PacketDecoder(inputFormat: inputFormat) else { return [] }
    var buffers: [AVAudioPCMBuffer] = []
    var index = start ?? stream.startIndex
    while let batch = stream.read(from: index, maxCount: LiveStreamEngine.batchPackets) {
        if let pcm = try decoder.decode(batch.buffer) { buffers.append(pcm) }
        index = batch.endIndex
    }
    return buffers
}

func bufferedFixture(_ name: String) throws -> StreamBuffer {
    let stream = StreamBuffer()
    try MP3StreamParser(buffer: stream).parse(fixture(name))
    return stream
}

/// Inserts 600 junk bytes after every 7th frame of a 44.1 kHz MPEG-1 Layer III file.
private func withJunkBetweenFrames(_ mp3: Data) throws -> Data {
    let bytes = [UInt8](mp3)
    func frameLength(at i: Int) -> Int? {
        guard i + 4 <= bytes.count, bytes[i] == 0xFF, bytes[i + 1] & 0xE0 == 0xE0 else { return nil }
        let kbps = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0][Int(bytes[i + 2] >> 4)]
        guard kbps > 0 else { return nil }
        return 144 * kbps * 1_000 / 44_100 + Int((bytes[i + 2] >> 1) & 1)
    }
    var i = 0
    while i < bytes.count, frameLength(at: i) == nil { i += 1 }
    var output = Array(bytes[..<i])
    var frameCount = 0
    while let length = frameLength(at: i), i + length <= bytes.count {
        output += bytes[i..<(i + length)]
        i += length
        frameCount += 1
        if frameCount % 7 == 0 { output += [UInt8](repeating: 0, count: 600) }
    }
    try #require(frameCount > 14)
    return Data(output)
}

func peak(of buffers: [AVAudioPCMBuffer]) -> Float {
    buffers.reduce(0) { result, buffer in
        var p: Float = 0
        vDSP_maxmgv(buffer.floatChannelData![0], 1, &p, vDSP_Length(buffer.frameLength))
        return max(result, p)
    }
}

@Suite("MP3 stream decoder")
struct MP3StreamDecoderTests {

    @Test(arguments: [417, 4_096, 65_536])
    func decodesTheToneInAnyChunkSize(chunkSize: Int) throws {
        let buffers = try decode(fixture("tone"), chunkSize: chunkSize)
        let frames = buffers.reduce(0) { $0 + Int($1.frameLength) }
        #expect(frames > 44_100)   // most of the 2 s fixture
        #expect(peak(of: buffers) > 0.01)
        #expect(buffers.first?.format.commonFormat == .pcmFormatFloat32)
    }

    /// A live stream is joined mid-frame; the parser must resync rather than fail.
    @Test func resyncsWhenStartingMidFrame() throws {
        let data = try fixture("tone").dropFirst(1_001)
        let buffers = try decode(Data(data), chunkSize: 4_096)
        #expect(peak(of: buffers) > 0.01)
    }

    /// `AudioFileStream` hands over the raw byte range, including anything it skipped between
    /// frames, so that range can be larger than the packets it describes. Copying it whole
    /// overran the compressed buffer and corrupted Core Audio's heap, which trapped later in an
    /// unrelated allocation or free. Hence the repeats: one overrun alone often survives.
    @Test func junkBetweenFramesIsSkippedWithoutOverrunningTheBuffer() throws {
        let data = try withJunkBetweenFrames(fixture("tone"))
        for _ in 0..<500 {
            let buffers = try decode(data, chunkSize: 16_384)
            let frames = buffers.reduce(0) { $0 + Int($1.frameLength) }
            #expect(frames > 44_100)   // the junk is dropped, the audio around it survives
        }
    }

    @Test func silenceDecodesToSilence() throws {
        let buffers = try decode(fixture("silence"), chunkSize: 4_096)
        #expect(!buffers.isEmpty)
        #expect(peak(of: buffers) < 0.001)
    }
}

@Suite("Audio levels")
struct AudioLevelsTests {

    private func window(from buffers: [AVAudioPCMBuffer]) throws -> [Float] {
        let size = Int(AudioLevels.fftSize)
        let samples = buffers.flatMap { b in
            Array(UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength)))
        }
        try #require(samples.count >= size * 2)
        return Array(samples[size..<(size * 2)])   // skip decoder priming at the start
    }

    @Test func toneLightsUpItsBandOnly() throws {
        let samples = try window(from: decode(fixture("tone"), chunkSize: 4_096))
        let bands = AudioLevels().levels(ofWindow: samples, sampleRate: 44_100)
        // 440 Hz sits in band 1 (150–500 Hz).
        #expect(bands[1] > 0.3)
        #expect(bands.indices.filter { $0 != 1 }.allSatisfy { bands[$0] < bands[1] })
    }

    @Test func silenceIsFlat() throws {
        let samples = try window(from: decode(fixture("silence"), chunkSize: 4_096))
        let bands = AudioLevels().levels(ofWindow: samples, sampleRate: 44_100)
        #expect(bands.allSatisfy { $0 == 0 })
    }

    @Test func disabledLevelsIgnoreAudioAndReadZero() throws {
        let buffers = try decode(fixture("tone"), chunkSize: 65_536)
        let levels = AudioLevels()
        levels.isEnabled = false
        buffers.forEach(levels.process)
        #expect(levels.snapshot().allSatisfy { $0 == 0 })

        levels.isEnabled = true
        buffers.forEach(levels.process)
        #expect(levels.snapshot()[1] > 0)

        levels.isEnabled = false
        #expect(levels.snapshot().allSatisfy { $0 == 0 })
    }
}
