import AVFoundation
import AudioToolbox

/// A rolling window (≈ 5 minutes) of the playing stream's **compressed** MP3 packets, so the
/// listener can rewind and then skip back to live.
///
/// Compressed, not PCM: at NTS's ~256 kbps that's ≈ 10 MB for five minutes, against ≈ 100 MB
/// of decoded Float32 stereo. `LiveStreamEngine` decodes just in time at the playhead.
///
/// Packets are addressed by a monotonic index that never resets (not even on `clear`). MP3
/// packets are a fixed number of frames, so index ↔ time is exact. They're stored in ~1 s
/// chunks — one contiguous `Data` each — so five minutes is ~300 allocations, not ~11 000.
///
/// Not thread-safe. Only touched on `LiveStreamEngine.queue`; `RadioPlayer` just holds the
/// reference across automatic reconnects so history survives a network blip.
nonisolated final class StreamBuffer: @unchecked Sendable {

    static let maxDuration: Double = 300
    /// Hard ceiling — evicts even unplayed history, so memory can never grow unbounded.
    static let hardLimit: Double = 320

    struct Format: Equatable {
        var sampleRate: Double
        var channels: UInt32
        var framesPerPacket: UInt32
        var formatFlags: UInt32
        var formatID: UInt32

        init(_ asbd: AudioStreamBasicDescription) {
            sampleRate = asbd.mSampleRate
            channels = asbd.mChannelsPerFrame
            framesPerPacket = asbd.mFramesPerPacket > 0 ? asbd.mFramesPerPacket : 1152
            formatFlags = asbd.mFormatFlags
            formatID = asbd.mFormatID
        }

        var secondsPerPacket: Double { sampleRate > 0 ? Double(framesPerPacket) / sampleRate : 0 }
    }

    /// A run of packets read out of one chunk, packed for `AVAudioConverter`.
    struct Batch {
        let buffer: AVAudioCompressedBuffer
        let startIndex: Int64
        let count: Int
        /// The first packet follows a gap (reconnect) — the decoder must be reset first.
        let followsGap: Bool
        var endIndex: Int64 { startIndex + Int64(count) }
    }

    private struct Chunk {
        let startIndex: Int64
        var data = Data()
        /// Offsets are relative to `data`.
        var descriptions: [AudioStreamPacketDescription] = []
        let followsGap: Bool
        var endIndex: Int64 { startIndex + Int64(descriptions.count) }
    }

    private(set) var format: Format?
    private(set) var inputFormat: AVAudioFormat?
    private var chunks: [Chunk] = []
    private(set) var endIndex: Int64 = 0
    private var pendingGap = false

    var startIndex: Int64 { chunks.first?.startIndex ?? endIndex }
    var isEmpty: Bool { startIndex == endIndex }

    private var packetsPerChunk: Int {
        guard let format, format.secondsPerPacket > 0 else { return 40 }
        return max(1, Int((1 / format.secondsPerPacket).rounded()))
    }

    // MARK: - Writing

    /// Sets the stream format. A different format to what's stored (e.g. after a reconnect
    /// lands on a different encoder) discards the history, since it can't be decoded together.
    func setFormat(_ asbd: AudioStreamBasicDescription) {
        let new = Format(asbd)
        guard new != format else { return }
        if format != nil { clear() }
        format = new
        var description = asbd
        inputFormat = AVAudioFormat(streamDescription: &description)
    }

    /// The next appended packet follows a gap in the audio (a new connection).
    func markDiscontinuity() {
        if !isEmpty { pendingGap = true }
    }

    func clear() {
        chunks.removeAll()
        pendingGap = false
    }

    /// Copies `packetCount` packets out of a parser callback. `byteCount` can span bytes the
    /// parser skipped between frames, so each packet is bounds-checked and packed.
    func append(bytes: UnsafeRawPointer, byteCount: UInt32,
                descriptions: UnsafePointer<AudioStreamPacketDescription>, packetCount: Int) {
        guard format != nil else { return }
        for i in 0..<packetCount {
            let description = descriptions[i]
            let size = Int(description.mDataByteSize)
            guard size > 0, description.mStartOffset >= 0,
                  description.mStartOffset + Int64(size) <= Int64(byteCount) else { continue }

            if pendingGap || chunks.isEmpty || chunks[chunks.count - 1].descriptions.count >= packetsPerChunk {
                var chunk = Chunk(startIndex: endIndex, followsGap: pendingGap)
                chunk.data.reserveCapacity(size * packetsPerChunk + 64)
                chunk.descriptions.reserveCapacity(packetsPerChunk)
                chunks.append(chunk)
                pendingGap = false
            }
            let last = chunks.count - 1
            let offset = Int64(chunks[last].data.count)
            chunks[last].data.append(bytes.advanced(by: Int(description.mStartOffset))
                .assumingMemoryBound(to: UInt8.self), count: size)
            chunks[last].descriptions.append(AudioStreamPacketDescription(
                mStartOffset: offset,
                mVariableFramesInPacket: description.mVariableFramesInPacket,
                mDataByteSize: description.mDataByteSize
            ))
            endIndex += 1
        }
    }

    /// Drops whole chunks more than `maxDuration` behind the write head, but only ones the
    /// playhead has finished with — and anything past `hardLimit` regardless.
    func evict(keepingFrom playhead: Int64) {
        while chunks.count > 1 {
            let tailAfterFirst = duration(from: chunks[1].startIndex, to: endIndex)
            let overHardLimit = duration(from: chunks[0].startIndex, to: endIndex) > Self.hardLimit
            let expired = tailAfterFirst >= Self.maxDuration && chunks[0].endIndex <= playhead
            guard expired || overHardLimit else { return }
            chunks.removeFirst()
        }
    }

    // MARK: - Reading

    func duration(from start: Int64, to end: Int64) -> Double {
        Double(max(0, end - start)) * (format?.secondsPerPacket ?? 0)
    }

    func packets(forSeconds seconds: Double) -> Int64 {
        guard let spp = format?.secondsPerPacket, spp > 0 else { return 0 }
        return Int64((seconds / spp).rounded())
    }

    /// Up to `maxCount` packets starting at `index`, never spanning two chunks.
    func read(from index: Int64, maxCount: Int) -> Batch? {
        guard let inputFormat, maxCount > 0, index >= startIndex, index < endIndex,
              let c = chunkIndex(containing: index) else { return nil }
        let chunk = chunks[c]
        let first = Int(index - chunk.startIndex)
        let count = min(maxCount, chunk.descriptions.count - first)
        let lastDescription = chunk.descriptions[first + count - 1]
        let base = Int(chunk.descriptions[first].mStartOffset)
        let byteLength = Int(lastDescription.mStartOffset) + Int(lastDescription.mDataByteSize) - base
        var maxPacketSize = 0
        for i in first..<(first + count) {
            maxPacketSize = max(maxPacketSize, Int(chunk.descriptions[i].mDataByteSize))
        }

        let buffer = AVAudioCompressedBuffer(
            format: inputFormat, packetCapacity: AVAudioPacketCount(count), maximumPacketSize: maxPacketSize
        )
        guard let outDescriptions = buffer.packetDescriptions,
              byteLength <= Int(buffer.byteCapacity) else { return nil }
        chunk.data.withUnsafeBytes { raw in
            buffer.data.copyMemory(from: raw.baseAddress! + base, byteCount: byteLength)
        }
        for i in 0..<count {
            var description = chunk.descriptions[first + i]
            description.mStartOffset -= Int64(base)
            outDescriptions[i] = description
        }
        buffer.packetCount = AVAudioPacketCount(count)
        buffer.byteLength = UInt32(byteLength)
        return Batch(buffer: buffer, startIndex: index, count: count,
                     followsGap: first == 0 && chunk.followsGap)
    }

    /// Whether a gap starts anywhere in `(from, to]` — i.e. decoding across it would be wrong.
    func hasGap(after from: Int64, through to: Int64) -> Bool {
        chunks.contains { $0.followsGap && $0.startIndex > from && $0.startIndex <= to }
    }

    private func chunkIndex(containing index: Int64) -> Int? {
        var low = 0, high = chunks.count - 1
        while low <= high {
            let mid = (low + high) / 2
            if index < chunks[mid].startIndex { high = mid - 1 }
            else if index >= chunks[mid].endIndex { low = mid + 1 }
            else { return mid }
        }
        return nil
    }

    /// Bytes held — for tests and diagnostics.
    var byteCount: Int { chunks.reduce(0) { $0 + $1.data.count } }
}
