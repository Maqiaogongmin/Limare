import Foundation
import AVFoundation

public protocol LiveVoiceAudioControlling: AnyObject, Sendable {
    var onInputAudioChunk: (@Sendable (Data) -> Void)? { get set }
    var onAudioError: (@Sendable (String) -> Void)? { get set }
    var onAudioLevel: (@Sendable (_ inputLevel: Float, _ outputLevel: Float) -> Void)? { get set }
    var hasPendingOutputPlayback: Bool { get }
    func start(spec: LiveVoiceAudioSpec, enableInput: Bool) throws
    func setInputMuted(_ muted: Bool)
    func enqueueOutputAudio(_ pcm16Data: Data, itemID: String?)
    func interruptPlayback() -> (itemID: String?, playedMs: Int)
    func stop()
}

public extension LiveVoiceAudioControlling {
    func start(spec: LiveVoiceAudioSpec) throws {
        try start(spec: spec, enableInput: true)
    }
}

public enum LiveVoiceAudioError: LocalizedError, Sendable {
    case invalidHardwareFormat
    case converterCreationFailed
    case engineStartFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidHardwareFormat:
            return String(localized: "Invalid audio format from microphone or output device.")
        case .converterCreationFailed:
            return String(localized: "Failed to initialize live audio converter.")
        case .engineStartFailed(let reason):
            return String(localized: "Failed to start live audio engine: \(reason)")
        }
    }
}

public final class LiveVoiceAudioIO: LiveVoiceAudioControlling, @unchecked Sendable {
    public var onInputAudioChunk: (@Sendable (Data) -> Void)? {
        get { lock.withLock { _onInputAudioChunk } }
        set { lock.withLock { _onInputAudioChunk = newValue } }
    }

    public var onAudioError: (@Sendable (String) -> Void)? {
        get { lock.withLock { _onAudioError } }
        set { lock.withLock { _onAudioError = newValue } }
    }

    public var onAudioLevel: (@Sendable (_ inputLevel: Float, _ outputLevel: Float) -> Void)? {
        get { lock.withLock { _onAudioLevel } }
        set { lock.withLock { _onAudioLevel = newValue } }
    }

    public var hasPendingOutputPlayback: Bool {
        playbackQueue.sync { self.pendingBufferCount > 0 }
    }

    private let lock = NSLock()
    private let playbackQueue = DispatchQueue(label: "app.limare.livevoice.playback")
    private let configQueue = DispatchQueue(label: "app.limare.livevoice.config")

    // Engine / input / config state (guarded exclusively by `lock`; never nest `playbackQueue.sync` inside `lock`)
    private var _onInputAudioChunk: (@Sendable (Data) -> Void)?
    private var _onAudioError: (@Sendable (String) -> Void)?
    private var _onAudioLevel: (@Sendable (_ inputLevel: Float, _ outputLevel: Float) -> Void)?
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private var activeSpec: LiveVoiceAudioSpec?
    private var activeEnableInput = true
    private var isRunning = false
    private var isInputMuted = false
    private var inputAccumulator = Data()
    private var chunkByteSize = 1920
    private var engineGeneration: UInt64 = 0
    private var pendingConfigWorkItem: DispatchWorkItem?
    private var currentInputLevel: Float = 0
    private var currentOutputLevel: Float = 0
    private var lastLevelReportUptime: TimeInterval = 0

    // Output playback state (owned exclusively by `playbackQueue`)
    private var playerNode: AVAudioPlayerNode?
    private var playbackFormat: AVAudioFormat?
    private var playbackOutputSampleRate: Int = 24_000
    private var activeItemID: String?
    private var enqueuedFrames: Int64 = 0
    private var anchorPlayerFrames: Int64 = 0
    private var pendingBufferCount = 0
    private var playbackGeneration: UInt64 = 0

    public init() {}

    deinit {
        stop()
    }

    public func start(spec: LiveVoiceAudioSpec, enableInput: Bool = true) throws {
        stop()
        try startEngine(spec: spec, enableInput: enableInput)
    }

    public func setInputMuted(_ muted: Bool) {
        let notify: (@Sendable (Float, Float) -> Void)? = lock.withLock {
            self.isInputMuted = muted
            if muted {
                self.inputAccumulator.removeAll(keepingCapacity: true)
                self.currentInputLevel = 0
                return self._onAudioLevel
            }
            return nil
        }
        if muted, let notify {
            let out = lock.withLock { self.currentOutputLevel }
            notify(0, out)
        }
    }

    public func enqueueOutputAudio(_ pcm16Data: Data, itemID: String?) {
        guard !pcm16Data.isEmpty else { return }
        let frameCount = pcm16Data.count / MemoryLayout<Int16>.size
        guard frameCount > 0 else { return }

        let canPlay = lock.withLock { self.isRunning }
        guard canPlay else { return }

        let outLevel = Self.computeNormalizedRMS(pcm16Data: pcm16Data)
        reportAudioLevel(input: nil, output: outLevel)

        playbackQueue.sync {
            guard let player = self.playerNode, let format = self.playbackFormat,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
                  let dst = buffer.floatChannelData?[0] else {
                return
            }

            buffer.frameLength = AVAudioFrameCount(frameCount)
            pcm16Data.withUnsafeBytes { rawBuffer in
                guard let src = rawBuffer.bindMemory(to: Int16.self).baseAddress else { return }
                let scale: Float = 1.0 / 32768.0
                for i in 0..<frameCount {
                    let sample = Int16(littleEndian: src[i])
                    dst[i] = Float(sample) * scale
                }
            }

            if self.pendingBufferCount == 0 || (itemID != nil && itemID != self.activeItemID) {
                self.activeItemID = itemID
                self.enqueuedFrames = 0
                self.anchorPlayerFrames = Self.currentPlayerFrame(player: player)
            }
            self.enqueuedFrames += Int64(frameCount)
            self.pendingBufferCount += 1
            let gen = self.playbackGeneration

            if !player.isPlaying {
                player.play()
            }
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                // Always hop asynchronously onto playbackQueue so AVAudioPlayerNode.stop() never deadlocks.
                self?.playbackQueue.async {
                    self?.handleBufferPlayedBack(generation: gen)
                }
            }
        }
    }

    public func interruptPlayback() -> (itemID: String?, playedMs: Int) {
        let result: (itemID: String?, playedMs: Int) = playbackQueue.sync {
            guard let player = self.playerNode, self.pendingBufferCount > 0 else {
                return (nil, 0)
            }
            let currentFrames = Self.currentPlayerFrame(player: player)
            let playedFrames = max(0, min(self.enqueuedFrames, currentFrames - self.anchorPlayerFrames))
            let playedMs = self.playbackOutputSampleRate > 0
                ? Int((Double(playedFrames) * 1000.0) / Double(self.playbackOutputSampleRate))
                : 0
            let interruptedItem = self.activeItemID

            self.playbackGeneration &+= 1
            self.activeItemID = nil
            self.enqueuedFrames = 0
            self.anchorPlayerFrames = 0
            self.pendingBufferCount = 0

            player.stop()
            player.play()
            return (interruptedItem, playedMs)
        }
        reportAudioLevel(input: nil, output: 0, force: true)
        return result
    }

    public func stop() {
        let (oldEngine, oldObserver, workItem, hadInput): (AVAudioEngine?, NSObjectProtocol?, DispatchWorkItem?, Bool) = lock.withLock {
            let e = self.engine
            let o = self.configObserver
            let w = self.pendingConfigWorkItem
            let hi = self.activeEnableInput
            self.engine = nil
            self.configObserver = nil
            self.pendingConfigWorkItem = nil
            self.activeSpec = nil
            self.activeEnableInput = true
            self.isRunning = false
            self.isInputMuted = false
            self.currentInputLevel = 0
            self.currentOutputLevel = 0
            self.inputAccumulator.removeAll(keepingCapacity: false)
            self.engineGeneration &+= 1
            return (e, o, w, hi)
        }

        workItem?.cancel()
        if let oldObserver {
            NotificationCenter.default.removeObserver(oldObserver)
        }

        playbackQueue.sync {
            let oldPlayer = self.playerNode
            self.playbackGeneration &+= 1
            self.playerNode = nil
            self.playbackFormat = nil
            self.activeItemID = nil
            self.enqueuedFrames = 0
            self.anchorPlayerFrames = 0
            self.pendingBufferCount = 0
            oldPlayer?.stop()
        }

        if let oldEngine {
            if hadInput {
                oldEngine.inputNode.removeTap(onBus: 0)
            }
            oldEngine.stop()
        }
    }

    private func startEngine(spec: LiveVoiceAudioSpec, enableInput: Bool) throws {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)

        let hardwareOutputFormat = engine.outputNode.outputFormat(forBus: 0)
        guard hardwareOutputFormat.sampleRate > 0, hardwareOutputFormat.channelCount > 0,
              let outputPlaybackFormat = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: Double(spec.outputSampleRate),
                  channels: 1,
                  interleaved: false
              ) else {
            throw LiveVoiceAudioError.invalidHardwareFormat
        }

        var capturedInputFormat: AVAudioFormat?
        var capturedMonoFloatFormat: AVAudioFormat?
        var capturedTargetInputFormat: AVAudioFormat?
        var capturedConverter: AVAudioConverter?
        var needsMonoNormalization = false

        if enableInput {
            let inputNode = engine.inputNode
            // Enable macOS hardware echo cancellation (AEC) so speaker output does not re-trigger barge-in.
            try? inputNode.setVoiceProcessingEnabled(true)

            let inputFormat = inputNode.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
                throw LiveVoiceAudioError.invalidHardwareFormat
            }
            needsMonoNormalization = inputFormat.channelCount > 1 || inputFormat.commonFormat != .pcmFormatFloat32
            guard let monoFloatFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: inputFormat.sampleRate,
                channels: 1,
                interleaved: false
            ),
            let targetInputFormat = AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: Double(spec.inputSampleRate),
                channels: 1,
                interleaved: true
            ),
            let converter = AVAudioConverter(
                from: needsMonoNormalization ? monoFloatFormat : inputFormat,
                to: targetInputFormat
            ) else {
                throw LiveVoiceAudioError.converterCreationFailed
            }
            capturedInputFormat = inputFormat
            capturedMonoFloatFormat = monoFloatFormat
            capturedTargetInputFormat = targetInputFormat
            capturedConverter = converter
        }

        engine.connect(player, to: engine.mainMixerNode, format: outputPlaybackFormat)

        let chunkBytes = max(640, (spec.inputSampleRate * MemoryLayout<Int16>.size) / 25)
        playbackQueue.sync {
            self.playbackGeneration &+= 1
            self.playerNode = player
            self.playbackFormat = outputPlaybackFormat
            self.playbackOutputSampleRate = spec.outputSampleRate
            self.activeItemID = nil
            self.enqueuedFrames = 0
            self.anchorPlayerFrames = 0
            self.pendingBufferCount = 0
        }

        let capturedGen: UInt64 = lock.withLock {
            self.engineGeneration &+= 1
            self.engine = engine
            self.activeSpec = spec
            self.activeEnableInput = enableInput
            self.chunkByteSize = chunkBytes
            self.currentInputLevel = 0
            self.currentOutputLevel = 0
            self.inputAccumulator.removeAll(keepingCapacity: true)
            self.isRunning = true
            return self.engineGeneration
        }

        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.scheduleConfigurationChange(engineGeneration: capturedGen)
        }
        lock.withLock {
            if self.engineGeneration == capturedGen {
                self.configObserver = observer
            } else {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        if enableInput,
           let inputFormat = capturedInputFormat,
           let targetInputFormat = capturedTargetInputFormat,
           let converter = capturedConverter {
            engine.inputNode.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
                self?.processInputBuffer(
                    buffer,
                    monoFloatFormat: needsMonoNormalization ? capturedMonoFloatFormat : nil,
                    targetFormat: targetInputFormat,
                    converter: converter,
                    targetRate: Double(spec.inputSampleRate)
                )
            }
        }

        do {
            try engine.start()
            playbackQueue.sync {
                if self.playerNode === player {
                    player.play()
                }
            }
        } catch {
            NotificationCenter.default.removeObserver(observer)
            if enableInput {
                engine.inputNode.removeTap(onBus: 0)
            }
            playbackQueue.sync {
                self.playbackGeneration &+= 1
                self.playerNode = nil
                self.playbackFormat = nil
                self.activeItemID = nil
                self.enqueuedFrames = 0
                self.anchorPlayerFrames = 0
                self.pendingBufferCount = 0
            }
            player.stop()
            engine.stop()
            lock.withLock {
                if self.engine === engine {
                    self.engine = nil
                    self.configObserver = nil
                    self.activeSpec = nil
                    self.activeEnableInput = true
                    self.isRunning = false
                }
            }
            throw LiveVoiceAudioError.engineStartFailed(error.localizedDescription)
        }
    }

    private func handleBufferPlayedBack(generation: UInt64) {
        guard self.playbackGeneration == generation else { return }
        self.pendingBufferCount = max(0, self.pendingBufferCount - 1)
        if self.pendingBufferCount == 0 {
            self.activeItemID = nil
            self.enqueuedFrames = 0
            self.anchorPlayerFrames = 0
            self.reportAudioLevel(input: nil, output: 0, force: true)
        }
    }

    private func processInputBuffer(
        _ buffer: AVAudioPCMBuffer,
        monoFloatFormat: AVAudioFormat?,
        targetFormat: AVAudioFormat,
        converter: AVAudioConverter,
        targetRate: Double
    ) {
        let sourceBuffer: AVAudioPCMBuffer
        if let monoFloatFormat, buffer.format.channelCount != 1 || buffer.format.commonFormat != .pcmFormatFloat32 {
            guard let monoBuf = Self.downmixToMonoFloat(buffer, monoFormat: monoFloatFormat) else { return }
            sourceBuffer = monoBuf
        } else {
            sourceBuffer = buffer
        }

        let inputSampleRate = max(1.0, sourceBuffer.format.sampleRate)
        let frameCapacity = AVAudioFrameCount(Double(sourceBuffer.frameLength) * targetRate / inputSampleRate) + 256
        guard frameCapacity > 0,
              let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: frameCapacity) else {
            return
        }

        var error: NSError?
        var consumed = false
        let status = converter.convert(to: converted, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return sourceBuffer
        }
        guard (status == .haveData || status == .inputRanDry),
              let channelData = converted.int16ChannelData else {
            return
        }

        let bytesCount = Int(converted.frameLength) * MemoryLayout<Int16>.size
        guard bytesCount > 0 else { return }
        let chunk = Data(bytes: channelData[0], count: bytesCount)
        let inLevel = Self.computeNormalizedRMS(pcm16Data: chunk)

        let (chunksToSend, callback): ([Data], (@Sendable (Data) -> Void)?) = lock.withLock {
            guard self.isRunning, !self.isInputMuted else {
                return ([], nil)
            }
            self.inputAccumulator.append(chunk)
            var out: [Data] = []
            while self.inputAccumulator.count >= self.chunkByteSize {
                let piece = Data(self.inputAccumulator.prefix(self.chunkByteSize))
                self.inputAccumulator.removeFirst(self.chunkByteSize)
                out.append(piece)
            }
            return (out, self._onInputAudioChunk)
        }

        if callback != nil {
            reportAudioLevel(input: inLevel, output: nil)
        }

        guard let callback else { return }
        for piece in chunksToSend {
            callback(piece)
        }
    }

    private static func downmixToMonoFloat(
        _ buffer: AVAudioPCMBuffer,
        monoFormat: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0,
              let monoBuf = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength),
              let dst = monoBuf.floatChannelData?[0] else {
            return nil
        }
        monoBuf.frameLength = buffer.frameLength

        if let floatChannels = buffer.floatChannelData {
            let chCount = Int(buffer.format.channelCount)
            if chCount == 1 {
                dst.update(from: floatChannels[0], count: frameCount)
                return monoBuf
            }
            let scale = 1.0 / Float(max(1, chCount))
            for i in 0..<frameCount {
                var sum: Float = 0
                for c in 0..<chCount {
                    sum += floatChannels[c][i]
                }
                dst[i] = sum * scale
            }
            return monoBuf
        }

        // Fallback via temporary AVAudioConverter for non-float hardware formats.
        guard let fallbackConverter = AVAudioConverter(from: buffer.format, to: monoFormat) else {
            return nil
        }
        var err: NSError?
        var consumed = false
        let st = fallbackConverter.convert(to: monoBuf, error: &err) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        return (st == .haveData || st == .inputRanDry) ? monoBuf : nil
    }

    private func scheduleConfigurationChange(engineGeneration: UInt64) {
        let workItem = DispatchWorkItem { [weak self] in
            self?.handleConfigurationChange(expectedGeneration: engineGeneration)
        }
        let previousWorkItem: DispatchWorkItem? = lock.withLock {
            guard self.isRunning, self.engineGeneration == engineGeneration else { return nil }
            let prev = self.pendingConfigWorkItem
            self.pendingConfigWorkItem = workItem
            return prev
        }
        previousWorkItem?.cancel()
        configQueue.asyncAfter(deadline: .now() + .milliseconds(150), execute: workItem)
    }

    private func handleConfigurationChange(expectedGeneration: UInt64) {
        let state: (spec: LiveVoiceAudioSpec, enableInput: Bool, wasMuted: Bool, oldEngine: AVAudioEngine?, oldObserver: NSObjectProtocol?)? = lock.withLock {
            guard self.isRunning, self.engineGeneration == expectedGeneration, let spec = self.activeSpec else {
                return nil
            }
            let enableInput = self.activeEnableInput
            let muted = self.isInputMuted
            let e = self.engine
            let o = self.configObserver
            self.engine = nil
            self.configObserver = nil
            self.pendingConfigWorkItem = nil
            self.isRunning = false
            return (spec, enableInput, muted, e, o)
        }
        guard let state else { return }

        if let oldObserver = state.oldObserver {
            NotificationCenter.default.removeObserver(oldObserver)
        }
        playbackQueue.sync {
            let oldPlayer = self.playerNode
            self.playbackGeneration &+= 1
            self.playerNode = nil
            self.playbackFormat = nil
            self.activeItemID = nil
            self.enqueuedFrames = 0
            self.anchorPlayerFrames = 0
            self.pendingBufferCount = 0
            oldPlayer?.stop()
        }
        if let oldEngine = state.oldEngine {
            if state.enableInput {
                oldEngine.inputNode.removeTap(onBus: 0)
            }
            oldEngine.stop()
        }

        do {
            try startEngine(spec: state.spec, enableInput: state.enableInput)
            if state.wasMuted {
                setInputMuted(true)
            }
        } catch {
            let errorCallback = lock.withLock { self._onAudioError }
            errorCallback?(error.localizedDescription)
        }
    }

    private func reportAudioLevel(input: Float?, output: Float?, force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        let payload: ((@Sendable (Float, Float) -> Void), Float, Float)? = lock.withLock {
            if let input {
                self.currentInputLevel = min(1.0, max(0.0, input))
            }
            if let output {
                self.currentOutputLevel = min(1.0, max(0.0, output))
            }
            guard let cb = self._onAudioLevel else { return nil }
            guard force || (now - self.lastLevelReportUptime) >= 0.065 else { return nil }
            self.lastLevelReportUptime = now
            return (cb, self.currentInputLevel, self.currentOutputLevel)
        }
        payload?.0(payload!.1, payload!.2)
    }

    private static func computeNormalizedRMS(pcm16Data: Data) -> Float {
        let count = pcm16Data.count / MemoryLayout<Int16>.size
        guard count > 0 else { return 0 }
        var sumSquares: Double = 0
        pcm16Data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: Int16.self).baseAddress else { return }
            let strideStep = max(1, count / 160)
            var sampled = 0
            var idx = 0
            while idx < count {
                let sample = Double(Int16(littleEndian: base[idx])) / 32768.0
                sumSquares += sample * sample
                sampled += 1
                idx += strideStep
            }
            if sampled > 0 {
                sumSquares /= Double(sampled)
            }
        }
        let rms = Float(sqrt(sumSquares))
        return min(1.0, max(0.0, rms * 5.0))
    }

    private static func currentPlayerFrame(player: AVAudioPlayerNode) -> Int64 {
        guard let renderTime = player.lastRenderTime,
              let playerTime = player.playerTime(forNodeTime: renderTime) else {
            return 0
        }
        return max(0, playerTime.sampleTime)
    }
}
