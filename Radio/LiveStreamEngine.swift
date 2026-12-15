import AVFoundation
import AudioToolbox
import OSLog

/// Plays one live MP3 stream: `URLSession` → `MP3StreamParser` → `StreamBuffer` (rolling
/// compressed history) → `MP3PacketDecoder` → `AVAudioEngine`. Replaces `AVPlayer` so the app
/// can see the decoded samples (the waveform bars need them) and keep a rewind buffer.
///
/// At the live edge everything that arrives is decoded and scheduled straight away, exactly as
/// a plain live player would. After a rewind the playhead reads from the buffer instead, keeping
/// only ~2 s scheduled ahead; with no pause, the distance behind live stays constant until the
/// next seek.
///
/// All state lives on `queue` (shared by every engine, so a replaced engine's teardown is always
/// ordered before its successor touches the shared `StreamBuffer`); URLSession delegate
/// callbacks are delivered there too. Events are reported to the main actor in order. One
/// instance per connection — `RadioPlayer` builds a fresh one for reconnects.
nonisolated final class LiveStreamEngine: NSObject, URLSessionDataDelegate, @unchecked Sendable {

    enum Event: Equatable, Sendable {
        /// Waiting for enough audio to (re)start — initial connect or an underrun.
        case buffering
        case playing
        /// Network error, server closed the stream, or undecodable data. Terminal.
        case failed(String)
        /// Rewind state changed: whole seconds behind live, and whether there's history to go back to.
        case position(secondsBehindLive: Int, canRewind: Bool)
    }

    /// Audio queued before playback starts or resumes after an underrun.
    static let startThreshold: Double = 1.5
    /// How far ahead of the playhead to decode when playing from history.
    static let scheduleAhead: Double = 2.0
    /// Packets per decoded batch (~0.4 s at 44.1 kHz).
    static let batchPackets = 16
    /// History needed before the rewind control appears.
    static let minimumRewindHistory: Double = 1.0

    private static let queue = DispatchQueue(label: "com.garrill.Radio.stream", qos: .userInitiated)
    private var queue: DispatchQueue { Self.queue }

    private let url: URL
    private let levels: AudioLevels
    private let buffer: StreamBuffer
    private let onEvent: @MainActor (LiveStreamEngine, Event) -> Void

    // Everything below is only touched on `queue`.
    private var session: URLSession?
    private var parser: MP3StreamParser?
    private var decoder: MP3PacketDecoder?
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    /// Unity-gain mixer between the player and the output. The level tap sits here, before
    /// `mainMixerNode.outputVolume`, so the bars still move when the app volume is muted.
    private let analysisMixer = AVAudioMixerNode()
    private var pcmFormat: AVAudioFormat?
    private var queuedFrames: AVAudioFramePosition = 0
    private var isNodePlaying = false
    private var isStopped = false
    /// Bumped whenever scheduled buffers are discarded, so their late completions are ignored.
    private var generation = 0
    private var volumeLevel: Float
    private var lastEvent: Event?
    private var lastPosition: Event?
    private var configObserver: NSObjectProtocol?

    /// Next packet to decode and schedule.
    private var readIndex: Int64 = 0
    /// End of the last batch the player has finished playing — the audible position.
    private var playheadIndex: Int64 = 0
    /// Following the live edge (schedule everything) vs. playing from history.
    private var isLive = true
    /// Packets behind where live playback would be. Constant while behind (no pause).
    private var offsetPackets: Int64 = 0
    private var needsDecoderReset = true

    /// `buffer` may carry history from a previous connection to the same stream; this engine
    /// appends after a gap marker. `onEvent` receives the engine itself so the owner can drop
    /// events from a replaced engine without capturing it (which would be a retain cycle).
    init(url: URL, volume: Float, levels: AudioLevels, buffer: StreamBuffer = StreamBuffer(),
         onEvent: @escaping @MainActor (LiveStreamEngine, Event) -> Void) {
        self.url = url
        self.volumeLevel = volume
        self.levels = levels
        self.buffer = buffer
        self.onEvent = onEvent
        super.init()
    }

    /// App-level output volume (0…1). Applied after the level tap.
    var volume: Float {
        get { queue.sync { volumeLevel } }
        set {
            queue.async { [self] in
                volumeLevel = newValue
                engine.mainMixerNode.outputVolume = newValue
            }
        }
    }

    func start() {
        queue.async { [self] in
            guard !isStopped, session == nil else { return }
            buffer.markDiscontinuity()
            readIndex = buffer.endIndex
            playheadIndex = readIndex
            parser = MP3StreamParser(buffer: buffer) { [weak self] in self?.packetsArrived() }
            let delegateQueue = OperationQueue()
            delegateQueue.underlyingQueue = queue
            delegateQueue.maxConcurrentOperationCount = 1
            let config = URLSessionConfiguration.default
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.timeoutIntervalForRequest = 15
            let session = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
            self.session = session
            emit(.buffering)
            publishPosition()
            session.dataTask(with: url).resume()
        }
    }

    /// Tears everything down. Idempotent; no events are emitted afterwards.
    func stop() {
        queue.async { [self] in
            guard !isStopped else { return }
            isStopped = true
            teardown()
        }
    }

    /// Jumps back (negative) or forward (positive) by `seconds`, clamped to the buffered history.
    /// Forward past live lands on live.
    func seek(by seconds: Double) {
        queue.async { [self] in
            guard !isStopped, pcmFormat != nil else { return }
            let delta = buffer.packets(forSeconds: seconds)
            if isLive, delta >= 0 { return }
            let liveTarget = playheadIndex + offsetPackets
            if delta >= offsetPackets { return reposition(to: liveTarget, live: true) }
            let target = max(buffer.startIndex, playheadIndex + delta)
            reposition(to: target, live: false)
        }
    }

    func seekToLive() {
        queue.async { [self] in
            guard !isStopped, pcmFormat != nil, !isLive else { return }
            reposition(to: playheadIndex + offsetPackets, live: true)
        }
    }

    // MARK: - URLSessionDataDelegate (on `queue`)

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            completionHandler(.cancel)
            fail("HTTP \(http.statusCode)")
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !isStopped else { return }
        do {
            try parser?.parse(data)
        } catch {
            fail("decode: \(error.localizedDescription)")
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !isStopped else { return }
        fail(error?.localizedDescription ?? "stream ended")
    }

    // MARK: - Playback (on `queue`)

    private func packetsArrived() {
        guard !isStopped else { return }
        // A format change cleared the history — nothing before the new data is playable.
        if readIndex < buffer.startIndex {
            readIndex = buffer.startIndex
            playheadIndex = readIndex
            offsetPackets = 0
            isLive = true
            needsDecoderReset = true
        }
        buffer.evict(keepingFrom: playheadIndex)
        pump()
    }

    /// Decodes and schedules from `readIndex`: everything available when live, ~2 s ahead otherwise.
    private func pump() {
        guard !isStopped else { return }
        if decoder == nil {
            guard let inputFormat = buffer.inputFormat else { return }
            guard let decoder = MP3PacketDecoder(inputFormat: inputFormat) else {
                return fail("decode: unsupported format")
            }
            self.decoder = decoder
        }
        guard let decoder else { return }

        // Evicted out from under the playhead (hard limit) — skip forward to what's left.
        if readIndex < buffer.startIndex {
            offsetPackets = max(0, offsetPackets - (buffer.startIndex - readIndex))
            readIndex = buffer.startIndex
            needsDecoderReset = true
        }

        while readIndex < buffer.endIndex, isLive || queuedSeconds < Self.scheduleAhead {
            guard let batch = buffer.read(from: readIndex, maxCount: Self.batchPackets) else { break }
            if needsDecoderReset || batch.followsGap {
                decoder.reset()
                prime(decoder, before: batch)
                needsDecoderReset = false
            }
            readIndex = batch.endIndex
            do {
                if let pcm = try decoder.decode(batch.buffer) { schedule(pcm, endIndex: batch.endIndex) }
            } catch {
                return fail("decode: \(error.localizedDescription)")
            }
            guard !isStopped else { return }
        }

        // Caught up to the write head while behind — that's live now.
        if !isLive, readIndex >= buffer.endIndex {
            isLive = true
            offsetPackets = 0
        }

        if !isNodePlaying, queuedSeconds >= Self.startThreshold {
            if !engine.isRunning {
                do { try engine.start() } catch {
                    return fail("audio engine: \(error.localizedDescription)")
                }
            }
            playerNode.play()
            isNodePlaying = true
            emit(.playing)
        }
        publishPosition()
    }

    /// After a reset, runs the two packets before `batch` through the decoder and discards the
    /// output, so MP3's bit reservoir is filled and the jump doesn't start with a click.
    private func prime(_ decoder: MP3PacketDecoder, before batch: StreamBuffer.Batch) {
        let from = max(buffer.startIndex, batch.startIndex - 2)
        guard from < batch.startIndex, !batch.followsGap,
              !buffer.hasGap(after: from, through: batch.startIndex),
              let priming = buffer.read(from: from, maxCount: Int(batch.startIndex - from)) else { return }
        _ = try? decoder.decode(priming.buffer)
    }

    private func schedule(_ pcm: AVAudioPCMBuffer, endIndex: Int64) {
        if pcmFormat == nil {
            do {
                try configureEngine(format: pcm.format)
            } catch {
                fail("audio engine: \(error.localizedDescription)")
                return
            }
        }
        let frames = AVAudioFramePosition(pcm.frameLength)
        let gen = generation
        queuedFrames += frames
        playerNode.scheduleBuffer(pcm, completionCallbackType: .dataConsumed) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.bufferConsumed(frames: frames, endIndex: endIndex, generation: gen) }
        }
    }

    private func bufferConsumed(frames: AVAudioFramePosition, endIndex: Int64, generation gen: Int) {
        guard !isStopped, gen == generation else { return }
        queuedFrames -= frames
        playheadIndex = endIndex
        if !isLive { pump() }
        if queuedFrames <= 0, isNodePlaying {
            // Underrun — the network fell behind. Hold until the threshold refills.
            queuedFrames = 0
            playerNode.pause()
            isNodePlaying = false
            levels.reset()
            emit(.buffering)
        }
        publishPosition()
    }

    /// Drops what's scheduled and resumes from `target`.
    private func reposition(to target: Int64, live: Bool) {
        generation += 1
        playerNode.stop()
        queuedFrames = 0
        isNodePlaying = false
        let liveTarget = playheadIndex + offsetPackets
        // Live: start with at least the normal start threshold queued, if it's there.
        let startMargin = buffer.packets(forSeconds: Self.startThreshold)
        let clamped = live
            ? max(buffer.startIndex, min(target, buffer.endIndex - startMargin))
            : max(buffer.startIndex, min(target, buffer.endIndex))
        isLive = live
        offsetPackets = live ? 0 : max(0, liveTarget - clamped)
        readIndex = clamped
        playheadIndex = clamped
        needsDecoderReset = true
        pump()
        if !isNodePlaying { emit(.buffering) }
    }

    private var queuedSeconds: Double {
        guard let rate = pcmFormat?.sampleRate, rate > 0 else { return 0 }
        return Double(queuedFrames) / rate
    }

    private func publishPosition() {
        let behind = offsetPackets > 0
            ? max(1, Int(buffer.duration(from: 0, to: offsetPackets).rounded())) : 0
        let canRewind = isNodePlaying
            && buffer.duration(from: buffer.startIndex, to: playheadIndex) >= Self.minimumRewindHistory
        let event = Event.position(secondsBehindLive: behind, canRewind: canRewind)
        guard !isStopped, event != lastPosition else { return }
        lastPosition = event
        dispatch(event)
    }

    private func configureEngine(format: AVAudioFormat) throws {
        pcmFormat = format
        engine.attach(playerNode)
        engine.attach(analysisMixer)
        engine.connect(playerNode, to: analysisMixer, format: format)
        engine.connect(analysisMixer, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = volumeLevel
        let levels = self.levels
        analysisMixer.installTap(onBus: 0, bufferSize: AudioLevels.fftSize, format: format) { buffer, _ in
            levels.process(buffer)
        }
        engine.prepare()
        try engine.start()

        // Output device changed (headphones, AirPlay, default device) — the engine stops and
        // drops what was scheduled. Restart it and refill from the playhead.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.handleConfigurationChange() }
        }
    }

    private func handleConfigurationChange() {
        guard !isStopped, let format = pcmFormat else { return }
        Log.player.notice("Audio configuration changed — restarting engine")
        generation += 1
        queuedFrames = 0
        isNodePlaying = false
        playerNode.stop()
        engine.connect(playerNode, to: analysisMixer, format: format)
        engine.connect(analysisMixer, to: engine.mainMixerNode, format: format)
        engine.prepare()
        do { try engine.start() } catch {
            fail("audio engine restart: \(error.localizedDescription)")
            return
        }
        // Replay from where the listener was rather than jumping to the live edge.
        readIndex = max(buffer.startIndex, playheadIndex)
        needsDecoderReset = true
        emit(.buffering)
        pump()
    }

    private func fail(_ reason: String) {
        guard !isStopped else { return }
        isStopped = true
        teardown()
        emit(.failed(reason), force: true)
    }

    private func teardown() {
        generation += 1
        session?.invalidateAndCancel()   // also releases the session's strong ref to us
        session = nil
        parser = nil
        decoder = nil
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        if pcmFormat != nil {
            analysisMixer.removeTap(onBus: 0)
            playerNode.stop()
            engine.stop()
        }
        queuedFrames = 0
        isNodePlaying = false
        levels.reset()
    }

    private func emit(_ event: Event, force: Bool = false) {
        guard force || !isStopped, event != lastEvent else { return }
        lastEvent = event
        dispatch(event)
    }

    private func dispatch(_ event: Event) {
        let onEvent = self.onEvent
        DispatchQueue.main.async {
            MainActor.assumeIsolated { onEvent(self, event) }
        }
    }
}

// MARK: - MP3 parsing

/// Incremental MP3 parser. Feed it arbitrary byte chunks (a stream may start mid-frame —
/// `AudioFileStream` resyncs); the format and compressed packets go straight into a
/// `StreamBuffer`, synchronously inside `parse`. Not thread-safe; owned by one queue.
nonisolated final class MP3StreamParser {
    private var streamID: AudioFileStreamID?
    private let buffer: StreamBuffer
    private let onPackets: () -> Void
    private var error: Error?

    /// `onPackets` fires after each batch of packets is appended to `buffer`.
    init(buffer: StreamBuffer, onPackets: @escaping () -> Void = {}) {
        self.buffer = buffer
        self.onPackets = onPackets
    }

    deinit {
        if let streamID { AudioFileStreamClose(streamID) }
    }

    func parse(_ data: Data) throws {
        if streamID == nil {
            let status = AudioFileStreamOpen(
                Unmanaged.passUnretained(self).toOpaque(),
                { clientData, stream, propertyID, _ in
                    Unmanaged<MP3StreamParser>.fromOpaque(clientData).takeUnretainedValue()
                        .propertyChanged(stream, propertyID)
                },
                { clientData, byteCount, packetCount, bytes, descriptions in
                    Unmanaged<MP3StreamParser>.fromOpaque(clientData).takeUnretainedValue()
                        .packets(byteCount, packetCount, bytes, descriptions)
                },
                kAudioFileMP3Type,
                &streamID
            )
            guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        }
        guard let streamID else { return }
        let status = data.withUnsafeBytes { raw in
            AudioFileStreamParseBytes(streamID, UInt32(raw.count), raw.baseAddress, [])
        }
        if let error { self.error = nil; throw error }
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    private func propertyChanged(_ stream: AudioFileStreamID, _ propertyID: AudioFileStreamPropertyID) {
        guard propertyID == kAudioFileStreamProperty_ReadyToProducePackets else { return }
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioFileStreamGetProperty(stream, kAudioFileStreamProperty_DataFormat, &size, &asbd) == noErr,
              AVAudioFormat(streamDescription: &asbd) != nil else {
            error = CocoaError(.fileReadCorruptFile)
            return
        }
        buffer.setFormat(asbd)
    }

    private func packets(
        _ byteCount: UInt32, _ packetCount: UInt32, _ bytes: UnsafeRawPointer,
        _ descriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
    ) {
        guard let descriptions, packetCount > 0, buffer.format != nil else { return }
        buffer.append(bytes: bytes, byteCount: byteCount,
                      descriptions: descriptions, packetCount: Int(packetCount))
        onPackets()
    }
}

// MARK: - MP3 decoding

/// Compressed MP3 packets → Float32 PCM. Keeps decoder state between calls so consecutive
/// batches decode seamlessly; `reset()` before jumping to a non-adjacent packet.
nonisolated final class MP3PacketDecoder {
    let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let framesPerPacket: AVAudioFrameCount

    init?(inputFormat: AVAudioFormat) {
        let asbd = inputFormat.streamDescription.pointee
        guard let output = AVAudioFormat(standardFormatWithSampleRate: asbd.mSampleRate,
                                         channels: max(asbd.mChannelsPerFrame, 1)),
              let converter = AVAudioConverter(from: inputFormat, to: output) else { return nil }
        self.outputFormat = output
        self.converter = converter
        self.framesPerPacket = max(asbd.mFramesPerPacket, 1152)
    }

    func reset() { converter.reset() }

    /// `nil` when the batch produced no audio yet (decoder warm-up).
    func decode(_ compressed: AVAudioCompressedBuffer) throws -> AVAudioPCMBuffer? {
        guard let pcm = AVAudioPCMBuffer(
            pcmFormat: outputFormat, frameCapacity: framesPerPacket * compressed.packetCount
        ) else { return nil }
        var supplied = false
        var convertError: NSError?
        let status = converter.convert(to: pcm, error: &convertError) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow   // keep decoder state for the next batch
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return compressed
        }
        if status == .error { throw convertError ?? CocoaError(.fileReadCorruptFile) }
        return pcm.frameLength > 0 ? pcm : nil
    }
}
