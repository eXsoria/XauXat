// Portions of the AVAudioEngine/RTCAudioDevice bridge are adapted from
// https://github.com/mstyura/RTCAudioDevice (MIT, Copyright 2022 Yury Yaroshevich).

import AVFoundation
import Foundation
import UIKit
import XauXatCore
import WebRTC

enum XauXatCallAmbience: String {
    case off, rain, traffic
}

@MainActor
final class XauXatRealtimeVoiceMasking: ObservableObject {
    static let shared = XauXatRealtimeVoiceMasking()

    @Published private(set) var enabled = false
    @Published private(set) var llvcEnabled = false
    @Published private(set) var preset: XauXatVoiceMaskPreset = .veil
    @Published private(set) var ambience: XauXatCallAmbience = .off
    @Published var failureMessage: String?
    private weak var activeCall: Call?

    private init() {}

    func beginCall(_ call: Call) {
        activeCall = call
        enabled = false
        llvcEnabled = false
        setAmbience(.off)
        preset = .veil
        failureMessage = nil
        if call.startWithModifiedVoice {
            setLLVCEnabled(true)
            return
        }
        XauXatRealtimeAudioDevice.shared.configureMasking(enabled: false, preset: .veil)
    }

    func setEnabled(_ enabled: Bool) {
        guard activeCall != nil else { return }
        self.enabled = enabled
        failureMessage = nil
        applySelection()
    }

    func setPreset(_ preset: XauXatVoiceMaskPreset) {
        guard activeCall != nil else { return }
        self.preset = preset
        failureMessage = nil
        applySelection()
    }

    private func applySelection() {
        llvcEnabled = enabled && preset == .stealth
        if llvcEnabled { XauXatLLVCCapture.warmUp() }
        XauXatRealtimeAudioDevice.shared.configureMasking(
            enabled: enabled && !llvcEnabled, preset: preset, llvc: llvcEnabled
        )
    }

    func setAmbience(_ ambience: XauXatCallAmbience) {
        guard activeCall != nil else { return }
        self.ambience = ambience
        XauXatRealtimeAudioDevice.shared.setAmbience(ambience)
    }

    func endCall(_ call: Call) {
        guard activeCall === call else { return }
        activeCall = nil
        XauXatRealtimeAudioDevice.shared.suspendCapture()
        enabled = false
        llvcEnabled = false
        ambience = .off
        failureMessage = nil
    }

    func reportFailure(_ reason: XauXatMaskFailure, _ message: String) {
        guard let activeCall, enabled || llvcEnabled else { return }
        activeCall.setupTimeline.recordMaskFailure(reason)
        failureMessage = message
    }

    func setLLVCEnabled(_ enabled: Bool) {
        guard activeCall != nil else { return }
        self.enabled = enabled
        if enabled { preset = .stealth }
        failureMessage = nil
        // Starting a masked call must never configure an intermediate raw path.
        applySelection()
    }
}

// Confined to WebRTC's audio worker. Multiple route notifications must not
// create parallel retries, and an old timer must never restart another call.
struct XauXatAudioStartRecovery {
    private var generation: UInt64 = 0
    private var attempts = 0
    private var pending = false

    mutating func reset() {
        generation &+= 1
        pending = false
        attempts = 0
    }

    mutating func schedule() -> (token: UInt64, delay: TimeInterval)? {
        let delays = [0.2, 0.6, 1.5, 3.0]
        guard !pending, attempts < delays.count else { return nil }
        generation &+= 1
        pending = true
        attempts += 1
        return (generation, delays[attempts - 1])
    }

    mutating func consume(_ token: UInt64) -> Bool {
        guard pending, token == generation else { return false }
        pending = false
        return true
    }
}

final class XauXatRealtimeAudioDevice: NSObject, RTCAudioDevice {
    static let shared = XauXatRealtimeAudioDevice()

    private struct AudioRoute: Equatable {
        struct Port: Equatable {
            let uid: String
            let dataSource: NSNumber?

            init(_ description: AVAudioSessionPortDescription) {
                uid = description.uid
                dataSource = description.selectedDataSource?.dataSourceID
            }
        }

        let inputs: [Port]
        let outputs: [Port]

        init(_ route: AVAudioSessionRouteDescription) {
            inputs = route.inputs.map(Port.init)
            outputs = route.outputs.map(Port.init)
        }
    }

    private let audioSession = AVAudioSession.sharedInstance()
    private let stateQueue = DispatchQueue(label: "pt.exsoria.xauxat.realtime-audio-device")
    private var delegateStorage: RTCAudioDeviceDelegate?
    private var observers: [NSObjectProtocol] = []
    private var engineConfigurationObserver: NSObjectProtocol?
    private var audioEngine: AVAudioEngine?
    private var engineRoute: AudioRoute?
    private var audioSinkNode: AVAudioSinkNode?
    private var audioSourceNode: AVAudioSourceNode?
    private var shouldPlay = false
    private var shouldRecord = false
    private var interrupted = false
    private var startRecovery = XauXatAudioStartRecovery()
    private var maskingEnabled = false
    private var captureSuspended = true
    private var maskingPreset: XauXatVoiceMaskPreset = .veil
    private var suppressInputUntil: CFTimeInterval = 0
    private var maskingPipelineFailed = false
    private var llvcEnabled = false
    private var maskingGeneration: UInt64 = 0
    // Changes synchronously with a call/effect selection. Unlike the PCM
    // generation this stays fixed during retries of the same selection.
    private var captureRevision: UInt64 = 0
    private var activeRevision: UInt64? {
        stateQueue.sync { captureSuspended ? nil : captureRevision }
    }
    private var ambience: XauXatCallAmbience = .off

    private var audioInputFormat: AVAudioFormat?
    private var audioOutputFormat: AVAudioFormat?
    private var cachedInputLatency: TimeInterval = 0
    private var cachedOutputLatency: TimeInterval = 0

    private var delegate: RTCAudioDeviceDelegate? {
        get { stateQueue.sync { delegateStorage } }
        set { stateQueue.sync { delegateStorage = newValue } }
    }

    private override init() {
        super.init()
    }

    func configureMasking(enabled: Bool, preset: XauXatVoiceMaskPreset, llvc: Bool = false) {
        let revision = stateQueue.sync { () -> UInt64 in
            captureSuspended = false
            captureRevision &+= 1
            maskingEnabled = enabled
            maskingPreset = preset
            llvcEnabled = llvc
            maskingGeneration &+= 1
            maskingPipelineFailed = false
            suppressInputUntil = CACurrentMediaTime() + 0.08
            return captureRevision
        }
        // Without a worker, the next WebRTC start reads the published state.
        guard let delegate else { return }
        delegate.dispatchAsync { [weak self, weak delegate] in
            guard let self, let delegate, self.delegate === delegate,
                  self.activeRevision == revision else { return }
            // A new generation owns new processing state. Publish it before
            // rebuilding so an old callback cannot send unmasked/previous PCM.
            self.startRecovery.reset()
            self.shutdownEngine()
            self.updateEngine()
        }
    }

    func suspendCapture() {
        stateQueue.sync {
            captureSuspended = true
            ambience = .off
            maskingGeneration &+= 1
        }
    }

    func setAmbience(_ ambience: XauXatCallAmbience) {
        stateQueue.sync { self.ambience = ambience }
    }

    private func currentMaskingState() -> (enabled: Bool, suppress: Bool, failed: Bool, llvc: Bool, generation: UInt64, suspended: Bool, ambience: XauXatCallAmbience) {
        stateQueue.sync {
            (maskingEnabled, CACurrentMediaTime() < suppressInputUntil, maskingPipelineFailed, llvcEnabled, maskingGeneration, captureSuspended, ambience)
        }
    }

    private func reportPipelineFailure(_ reason: XauXatMaskFailure, generation: UInt64? = nil) {
        let failedGeneration = stateQueue.sync { () -> UInt64? in
            guard !captureSuspended, (maskingEnabled || llvcEnabled), !maskingPipelineFailed,
                  generation == nil || generation == maskingGeneration else { return nil }
            maskingPipelineFailed = true
            return maskingGeneration
        }
        guard let failedGeneration else { return }
        // The microphone is already silent. While the route is still settling,
        // checkEngineStart retries for 5.3 s and usually succeeds, so only ask
        // the user about a failure that remains.
        DispatchQueue.main.asyncAfter(deadline: .now() + (reason.retriesStart ? 6 : 0)) {
            let current = self.currentMaskingState()
            guard current.generation == failedGeneration, current.failed, !current.suspended else { return }
            XauXatRealtimeVoiceMasking.shared.reportFailure(reason,
                NSLocalizedString(
                    "Voice masking is unavailable on the current audio route. Your microphone is muted until you disable masking or change route.",
                    comment: "real-time voice masking safe fallback"
                )
            )
        }
        logger.error("Realtime voice masking pipeline failed: \(reason.rawValue)")
    }

    private func shutdownEngine() {
        guard let audioEngine else { return }
        if let engineConfigurationObserver {
            NotificationCenter.default.removeObserver(engineConfigurationObserver)
            self.engineConfigurationObserver = nil
        }
        if audioEngine.isRunning { audioEngine.stop() }
        if let audioSinkNode {
            audioEngine.detach(audioSinkNode)
            self.audioSinkNode = nil
            delegate?.notifyAudioInputInterrupted()
        }
        if let audioSourceNode {
            audioEngine.detach(audioSourceNode)
            self.audioSourceNode = nil
            delegate?.notifyAudioOutputInterrupted()
        }
        self.audioEngine = nil
        engineRoute = nil
    }

    private func updateEngine() {
        defer { checkEngineStart() }
        do {
            // AVFAudio raises NSException for invalid native graphs; Swift's
            // engine.start() catch alone cannot prevent the process abort.
            try ObjC.catchException { self.updateEngineGraph() }
        } catch {
            logger.error("Call audio graph rejected: \(error.localizedDescription)")
            try? ObjC.catchException { self.shutdownEngine() }
            reportPipelineFailure(.graph)
        }
    }

    // startPlayout/startRecording accept WebRTC's intent even while iOS is
    // activating the route. An accepted request is not proof of running I/O.
    private func checkEngineStart() {
        guard let delegate, !interrupted, shouldPlay || shouldRecord,
              let revision = activeRevision else {
            startRecovery.reset()
            return
        }
        if audioEngine?.isRunning == true, !shouldPlay || audioSourceNode != nil,
           !shouldRecord || audioSinkNode != nil {
            startRecovery.reset()
            return
        }
        guard let retry = startRecovery.schedule() else { return }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + retry.delay) { [weak self, weak delegate] in
            guard let delegate, self?.delegate === delegate else { return }
            delegate.dispatchAsync { [weak self, weak delegate] in
                guard let self, let delegate, self.delegate === delegate,
                      self.startRecovery.consume(retry.token), !self.interrupted,
                      self.shouldPlay || self.shouldRecord, self.activeRevision == revision else { return }
                // Discard any partially constructed graph. Reuse the current
                // mask, mute and route choices without activating the session.
                try? ObjC.catchException { self.shutdownEngine() }
                self.updateEngine()
            }
        }
    }

    func sessionConfigured() {
        guard let delegate, let revision = activeRevision else { return }
        delegate.dispatchAsync { [weak self, weak delegate] in
            guard let self, let delegate, self.delegate === delegate,
                  !self.interrupted, self.shouldPlay || self.shouldRecord,
                  self.activeRevision == revision else { return }
            self.updateEngine()
        }
    }

    // Observe the active graph on its owning worker. A render timestamp does
    // not imply audible speech; the WebRTC energy counters are independent.
    func inspectPlayout(_ completion: @escaping (Bool?, Bool?) -> Void) {
        guard let delegate else { completion(nil, nil); return }
        delegate.dispatchAsync { [weak self, weak delegate] in
            guard let self, let delegate, self.delegate === delegate,
                  !self.currentMaskingState().suspended else { completion(nil, nil); return }
            completion(self.audioEngine?.isRunning == true, self.audioSourceNode?.lastRenderTime != nil)
        }
    }

    private func updateEngineGraph() {
        guard let delegate, (shouldPlay || shouldRecord), !interrupted else {
            shutdownEngine()
            return
        }

        if let engineRoute, engineRoute != AudioRoute(audioSession.currentRoute) {
            XauXatCallTiming.mark("audio.engine.rebuild.route_changed")
            shutdownEngine()
        }

        if let audioEngine {
            let inputChanged = shouldRecord && audioSinkNode != nil && {
                let format = audioEngine.inputNode.outputFormat(forBus: 0)
                return audioInputFormat?.sampleRate != format.sampleRate
                    || audioInputFormat?.channelCount != min(2, format.channelCount)
            }()
            let outputChanged = shouldPlay && audioSourceNode != nil && {
                let format = audioEngine.outputNode.outputFormat(forBus: 0)
                return audioOutputFormat?.sampleRate != format.sampleRate
                    || audioOutputFormat?.channelCount != format.channelCount
            }()
            if inputChanged || outputChanged {
                XauXatCallTiming.mark("audio.engine.rebuild.format")
                shutdownEngine()
            }
        }

        let shouldUseVoiceProcessing = audioSession.xauxatSupportsVoiceProcessing
        if let audioEngine,
           audioEngine.outputNode.isVoiceProcessingEnabled != shouldUseVoiceProcessing {
            XauXatCallTiming.mark("audio.engine.rebuild.voice_processing")
            shutdownEngine()
        }

        let engine: AVAudioEngine
        if let audioEngine {
            engine = audioEngine
        } else {
            engine = AVAudioEngine()
            engine.isAutoShutdownEnabled = true
            do {
                if engine.outputNode.isVoiceProcessingEnabled != shouldUseVoiceProcessing {
                    try engine.outputNode.setVoiceProcessingEnabled(shouldUseVoiceProcessing)
                }
            } catch {
                reportPipelineFailure(.voiceProcessing)
                return
            }
            engineConfigurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { [weak self, weak engine] _ in
                guard let self else { return }
                self.delegate?.dispatchAsync { [weak self, weak engine] in
                    guard let self, let engine, self.audioEngine === engine else { return }
                    self.updateEngine()
                }
            }
            self.audioEngine = engine
        }

        let ioUnit = engine.outputNode.auAudioUnit
        if ioUnit.isInputEnabled != shouldRecord || ioUnit.isOutputEnabled != shouldPlay {
            if engine.isRunning { engine.stop() }
            ioUnit.isInputEnabled = shouldRecord
            ioUnit.isOutputEnabled = shouldPlay
        }

        if shouldRecord {
            if audioSinkNode == nil {
                let inputFormat = engine.inputNode.outputFormat(forBus: 0)
                guard inputFormat.xauxatIsUsable else {
                    reportPipelineFailure(.inputFormat)
                    return
                }
                let channels = inputFormat.xauxatWebRTCChannels
                guard let rtcRecordFormat = AVAudioFormat(
                    commonFormat: .pcmFormatInt16,
                    sampleRate: inputFormat.sampleRate,
                    channels: channels,
                    interleaved: true
                ), let converter = XauXatRealtimeAudioConverter(from: inputFormat, to: rtcRecordFormat) else {
                    reportPipelineFailure(.converter)
                    return
                }

                let captureConfiguration = stateQueue.sync { () -> (Bool, UInt64, Bool, XauXatVoiceMaskPreset) in
                    maskingGeneration &+= 1
                    maskingPipelineFailed = false
                    suppressInputUntil = CACurrentMediaTime() + 0.08
                    return (llvcEnabled, maskingGeneration, maskingEnabled, maskingPreset)
                }
                let usesLLVC = captureConfiguration.0
                DispatchQueue.main.async {
                    let current = self.currentMaskingState()
                    if current.generation == captureConfiguration.1 && !current.failed {
                        XauXatRealtimeVoiceMasking.shared.failureMessage = nil
                    }
                }
                // The hardware input chain cannot contain TimePitch's format
                // converter. Always capture its native PCM directly; process
                // legacy effects in a separate, manually rendered engine.
                let pitch: XauXatRealtimePitch?
                do {
                    pitch = captureConfiguration.2 && !usesLLVC
                        ? try XauXatRealtimePitch(format: inputFormat, pitch: captureConfiguration.3.pitch)
                        : nil
                } catch {
                    // Finish connecting playout even if this input effect failed.
                    pitch = nil
                    reportPipelineFailure(.pitchSetup, generation: captureConfiguration.1)
                }

                let deliverRecordedData = delegate.deliverRecordedData
                let ambienceMixer = XauXatCallAmbienceMixer(sampleRate: inputFormat.sampleRate)
                let llvc: XauXatLLVCCapture?
                if usesLLVC {
                    llvc = XauXatLLVCCapture(format: inputFormat, channels: Int(channels)) { [weak self] generation, reason in
                        self?.reportPipelineFailure(reason, generation: generation)
                    }
                } else {
                    llvc = nil
                }
                let renderBlock: RTCAudioDeviceRenderRecordedDataBlock = { [weak self] _, _, _, frameCount, output, context in
                    guard let context else { return kAudio_ParamError }
                    let input = context.assumingMemoryBound(
                        to: (UnsafePointer<AudioBufferList>, XauXatCallAmbience, UInt64).self
                    ).pointee
                    let result = converter.convert(
                        frameCount: frameCount,
                        from: input.0,
                        to: output
                    )
                    if result == noErr {
                        ambienceMixer.mix(into: output, frames: Int(frameCount), selection: input.1)
                    }
                    // WebRTC can pull this block after a mode change was
                    // requested. Never return PCM from the previous generation.
                    if self?.currentMaskingState().generation != input.2 {
                        for buffer in UnsafeMutableAudioBufferListPointer(output) {
                            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
                        }
                    }
                    return result
                }
                let sink = AVAudioSinkNode { [weak self] timestamp, frameCount, inputData in
                    guard let self else { return noErr }
                    let masking = self.currentMaskingState()
                    guard !masking.suspended else { return noErr }
                    // Configuration is published before the delegate rebuilds
                    // the graph. Drop frames from the previous processing path.
                    guard masking.generation == captureConfiguration.1 else { return noErr }
                    var flags: AudioUnitRenderActionFlags = []
                    if masking.llvc {
                        guard frameCount > 0, !masking.suppress, !masking.failed else { return noErr }
                        guard var samples = llvc?.render(inputData, count: Int(frameCount), generation: masking.generation) else {
                            self.reportPipelineFailure(.stealthFormat, generation: masking.generation)
                            return noErr
                        }
                        ambienceMixer.mix(into: &samples, frames: Int(frameCount), selection: masking.ambience)
                        guard self.currentMaskingState().generation == masking.generation else { return noErr }
                        return deliverRecordedData(&flags, timestamp, 1, frameCount, &samples, nil, nil)
                    }
                    let processed: UnsafePointer<AudioBufferList>
                    if masking.enabled {
                        guard !masking.suppress, !masking.failed, let pitch else { return noErr }
                        guard let data = pitch.render(inputData, frames: frameCount) else {
                            self.reportPipelineFailure(.pitchRender, generation: masking.generation)
                            return noErr
                        }
                        processed = UnsafePointer(data)
                    } else {
                        processed = inputData
                    }
                    var context = (processed, masking.ambience, masking.generation)
                    return deliverRecordedData(&flags, timestamp, 1, frameCount, nil, &context, renderBlock)
                }
                engine.attach(sink)
                engine.connect(engine.inputNode, to: sink, format: inputFormat)
                audioSinkNode = sink
                audioInputFormat = rtcRecordFormat
                cachedInputLatency = audioSession.inputLatency
                delegate.notifyAudioInputParametersChange()
            }
        } else if let audioSinkNode {
            engine.detach(audioSinkNode)
            self.audioSinkNode = nil

        }

        if shouldPlay {
            if audioSourceNode == nil {
                let outputFormat = engine.outputNode.outputFormat(forBus: 0)
                guard outputFormat.xauxatIsUsable,
                      let rtcPlayFormat = AVAudioFormat(
                        commonFormat: .pcmFormatInt16,
                        sampleRate: outputFormat.sampleRate,
                        channels: outputFormat.xauxatWebRTCChannels,
                        interleaved: true
                      ) else {
                    reportPipelineFailure(.outputFormat)
                    shutdownEngine()
                    return
                }
                engine.connect(engine.mainMixerNode, to: engine.outputNode, format: outputFormat)
                let getPlayoutData = delegate.getPlayoutData
                let source = AVAudioSourceNode(format: rtcPlayFormat) { silence, timestamp, frameCount, outputData in
                    var flags: AudioUnitRenderActionFlags = []
                    let result = getPlayoutData(&flags, timestamp, 0, frameCount, outputData)
                    silence.pointee = ObjCBool(flags.contains(.unitRenderAction_OutputIsSilence))
                    return result
                }
                engine.attach(source)
                let sourceFormat = AVAudioFormat(standardFormatWithSampleRate: outputFormat.sampleRate, channels: rtcPlayFormat.channelCount)
                engine.connect(source, to: engine.mainMixerNode, format: sourceFormat)
                audioSourceNode = source
                audioOutputFormat = outputFormat
                cachedOutputLatency = audioSession.outputLatency
                delegate.notifyAudioOutputParametersChange()
            }
        } else if let audioSourceNode {
            engine.detach(audioSourceNode)
            self.audioSourceNode = nil
        }

        guard !engine.isRunning else { return }
        do {
            engine.prepare()
            try engine.start()
            engineRoute = AudioRoute(audioSession.currentRoute)
            if XauXatCallTiming.enabled {
                XauXatCallTiming.mark("audio.engine.started.capture=\(shouldRecord).playout=\(shouldPlay)")
            }
        } catch {
            XauXatCallTiming.mark("audio.engine.failed")
            reportPipelineFailure(.engineStart)
            // A route/activation notification can beat the scheduled retry.
            // Never reuse a sink whose mask was blocked by the failed start.
            shutdownEngine()
        }
    }

    private func subscribeToAudioSession() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: audioSession, queue: nil) { [weak self] note in
                guard let self,
                      let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber,
                      let type = AVAudioSession.InterruptionType(rawValue: rawType.uintValue) else { return }
                guard let delegate = self.delegate else { return }
                delegate.dispatchAsync { [weak self, weak delegate] in
                    guard let self, let delegate, self.delegate === delegate else { return }
                    self.interrupted = type == .began
                    self.updateEngine()
                }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: audioSession, queue: nil) { [weak self] _ in
                guard let self else { return }
                // The session can post route notifications without changing devices.
                self.delegate?.dispatchAsync { [weak self] in
                    self?.updateEngine()
                }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: audioSession, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.delegate?.dispatchAsync { [weak self] in
                    self?.shutdownEngine()
                    self?.updateEngine()
                }
            }
        ]
    }

    private func unsubscribeFromAudioSession() {
        let center = NotificationCenter.default
        observers.forEach(center.removeObserver)
        observers = []
    }

    var deviceInputSampleRate: Double { audioInputFormat?.sampleRate ?? max(8_000, audioSession.sampleRate) }
    var inputIOBufferDuration: TimeInterval { max(0.005, audioSession.ioBufferDuration) }
    var inputNumberOfChannels: Int { Int(audioInputFormat?.channelCount ?? 1) }
    var inputLatency: TimeInterval { cachedInputLatency }
    var deviceOutputSampleRate: Double { audioOutputFormat?.sampleRate ?? max(8_000, audioSession.sampleRate) }
    var outputIOBufferDuration: TimeInterval { max(0.005, audioSession.ioBufferDuration) }
    var outputNumberOfChannels: Int { Int(audioOutputFormat?.xauxatWebRTCChannels ?? 1) }
    var outputLatency: TimeInterval { cachedOutputLatency }
    var isInitialized: Bool { delegate != nil }

    func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
        guard self.delegate == nil else { return false }
        self.delegate = delegate
        subscribeToAudioSession()
        return true
    }

    func terminateDevice() -> Bool {
        shouldPlay = false
        shouldRecord = false
        interrupted = false
        updateEngine()
        unsubscribeFromAudioSession()
        delegate = nil
        return true
    }

    var isPlayoutInitialized: Bool { isInitialized }
    func initializePlayout() -> Bool { isPlayoutInitialized }
    var isPlaying: Bool { shouldPlay }
    func startPlayout() -> Bool {
        shouldPlay = true
        updateEngine()
        return true
    }
    func stopPlayout() -> Bool {
        shouldPlay = false
        updateEngine()
        return true
    }

    var isRecordingInitialized: Bool { isInitialized }
    func initializeRecording() -> Bool { isRecordingInitialized }
    var isRecording: Bool { shouldRecord }
    func startRecording() -> Bool {
        shouldRecord = true
        updateEngine()
        return true
    }
    func stopRecording() -> Bool {
        shouldRecord = false
        updateEngine()
        return true
    }
}

// Owned by the capture callback. Assets load before the audio engine starts.
final class XauXatCallAmbienceMixer {
    private static let rain = samples(named: "CallAmbienceRain")
    private static let traffic = samples(named: "CallAmbienceTraffic")
    private let rainSamples: [Int16]
    private let trafficSamples: [Int16]
    private let step: Double
    private let fadeStep: Float
    private var phase = 0.0
    private var rainGain: Float = 0
    private var trafficGain: Float = 0

    init(sampleRate: Double) {
        rainSamples = Self.rain
        trafficSamples = Self.traffic
        step = 16_000 / sampleRate
        fadeStep = Float(1 / (0.02 * sampleRate))
    }

    func mix(into buffer: UnsafeMutablePointer<AudioBufferList>, frames: Int, selection: XauXatCallAmbience) {
        guard selection != .off || rainGain > 0 || trafficGain > 0,
              frames > 0, buffer.pointee.mNumberBuffers == 1,
              let data = buffer.pointee.mBuffers.mData else { return }
        let channels = Int(buffer.pointee.mBuffers.mNumberChannels)
        guard channels > 0, frames <= Int(buffer.pointee.mBuffers.mDataByteSize) / (channels * MemoryLayout<Int16>.stride) else { return }
        let samples = data.assumingMemoryBound(to: Int16.self)
        let length = max(rainSamples.count, trafficSamples.count)
        guard length > 0 else { return }
        for frame in 0..<frames {
            let noise = Int(nextSample(selection: selection, length: length))
            for channel in 0..<channels {
                let index = frame * channels + channel
                samples[index] = Int16(clamping: Int(samples[index]) + noise)
            }
        }
    }

    func mix(into buffer: AVAudioPCMBuffer, selection: XauXatCallAmbience, remainingFrames: AVAudioFramePosition) throws {
        let length = max(rainSamples.count, trafficSamples.count)
        guard (selection == .rain ? !rainSamples.isEmpty : !trafficSamples.isEmpty),
              let channels = buffer.floatChannelData, !buffer.format.isInterleaved else {
            throw XauXatVoiceMaskError.renderingFailed
        }
        let frames = Int(buffer.frameLength)
        for frame in 0..<frames {
            let fadeOut = min(1, max(0, Float(remainingFrames - AVAudioFramePosition(frame + 1)) * fadeStep))
            let noise = nextSample(selection: selection, length: length) / 32_768 * fadeOut
            for channel in 0..<Int(buffer.format.channelCount) {
                channels[channel][frame] = min(1, max(-1, channels[channel][frame] + noise))
            }
        }
    }

    private func nextSample(selection: XauXatCallAmbience, length: Int) -> Float {
        rainGain = nextGain(rainGain, selected: selection == .rain)
        trafficGain = nextGain(trafficGain, selected: selection == .traffic)
        let noise = sample(rainSamples, gain: rainGain) + sample(trafficSamples, gain: trafficGain)
        phase += step
        if phase >= Double(length) { phase.formTruncatingRemainder(dividingBy: Double(length)) }
        return noise
    }

    private func nextGain(_ gain: Float, selected: Bool) -> Float {
        selected ? min(1, gain + fadeStep) : max(0, gain - fadeStep)
    }

    private func sample(_ samples: [Int16], gain: Float) -> Float {
        guard gain > 0, !samples.isEmpty else { return 0 }
        let offset = Int(phase)
        let index = offset % samples.count
        let first = Float(samples[index])
        let next = Float(samples[(index + 1) % samples.count])
        return (first + (next - first) * Float(phase - Double(offset))) * gain
    }

    private static func samples(named name: String) -> [Int16] {
        guard let data = NSDataAsset(name: name)?.data, data.count.isMultiple(of: MemoryLayout<Int16>.stride) else { return [] }
        var samples = [Int16](repeating: 0, count: data.count / MemoryLayout<Int16>.stride)
        _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return samples
    }
}

// A manual engine has no hardware IO chain. TimePitch can perform its internal
// conversion here without violating AVAudioInputNode's native-format contract.
// All buffers are allocated before capture; only the capture callback renders.
final class XauXatRealtimePitch {
    private static let capacity = 8192
    private let engine: AVAudioEngine
    private let output: AVAudioPCMBuffer
    private let renderBlock: AVAudioEngineManualRenderingBlock
    private let feed: Feed

    private final class Feed {
        let channels: Int
        let samples: UnsafeMutablePointer<Float>
        var read = 0
        var count = 0

        init(channels: Int) {
            self.channels = channels
            samples = .allocate(capacity: channels * XauXatRealtimePitch.capacity)
            samples.initialize(repeating: 0, count: channels * XauXatRealtimePitch.capacity)
        }

        deinit { samples.deallocate() }

        func append(_ input: UnsafePointer<AudioBufferList>, frames: Int) -> Bool {
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard frames <= XauXatRealtimePitch.capacity - count,
                  buffers.count == channels,
                  buffers.allSatisfy({ $0.mData != nil && Int($0.mDataByteSize) >= frames * MemoryLayout<Float>.stride }) else { return false }
            for channel in 0..<channels {
                let source = buffers[channel].mData!.assumingMemoryBound(to: Float.self)
                for frame in 0..<frames {
                    samples[channel * XauXatRealtimePitch.capacity + (read + count + frame) % XauXatRealtimePitch.capacity] = source[frame]
                }
            }
            count += frames
            return true
        }

        func pull(_ frames: Int, into output: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
            let buffers = UnsafeMutableAudioBufferListPointer(output)
            guard buffers.count == channels,
                  buffers.allSatisfy({ $0.mData != nil && Int($0.mDataByteSize) >= frames * MemoryLayout<Float>.stride }) else { return kAudio_ParamError }
            let available = min(frames, count)
            for channel in 0..<channels {
                let destination = buffers[channel].mData!.assumingMemoryBound(to: Float.self)
                for frame in 0..<available {
                    destination[frame] = samples[channel * XauXatRealtimePitch.capacity + (read + frame) % XauXatRealtimePitch.capacity]
                }
                // TimePitch can request lookahead while priming. Silence is the
                // only permitted substitute; never bypass the selected effect.
                if available < frames { destination.advanced(by: available).update(repeating: 0, count: frames - available) }
            }
            read = (read + available) % XauXatRealtimePitch.capacity
            count -= available
            return noErr
        }
    }

    init(format: AVAudioFormat, pitch: Float) throws {
        guard format.commonFormat == .pcmFormatFloat32, !format.isInterleaved,
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Self.capacity)) else {
            throw XauXatVoiceMaskError.renderingFailed
        }
        let engine = AVAudioEngine()
        let feed = Feed(channels: Int(format.channelCount))
        let source = AVAudioSourceNode(format: format) { _, _, frames, buffers in
            feed.pull(Int(frames), into: buffers)
        }
        let effect = AVAudioUnitTimePitch()
        effect.pitch = pitch
        effect.rate = 1
        engine.attach(source)
        engine.attach(effect)
        engine.connect(source, to: effect, format: format)
        engine.connect(effect, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.realtime, format: format, maximumFrameCount: AVAudioFrameCount(Self.capacity))
        engine.prepare()
        try engine.start()
        self.engine = engine
        self.feed = feed
        self.output = output
        renderBlock = engine.manualRenderingBlock
    }

    deinit { engine.stop() }

    func render(_ input: UnsafePointer<AudioBufferList>, frames: AVAudioFrameCount) -> UnsafeMutablePointer<AudioBufferList>? {
        guard frames > 0, frames <= AVAudioFrameCount(Self.capacity),
              feed.append(input, frames: Int(frames)) else { return nil }
        output.frameLength = frames
        var status: OSStatus = noErr
        guard renderBlock(frames, output.mutableAudioBufferList, &status) == .success, status == noErr else { return nil }
        return output.mutableAudioBufferList
    }
}

private final class XauXatRealtimeAudioConverter {
    private var converter: AudioConverterRef?

    init?(from: AVAudioFormat, to: AVAudioFormat) {
        guard from.sampleRate == to.sampleRate,
              AudioConverterNew(from.streamDescription, to.streamDescription, &converter) == noErr else {
            return nil
        }
    }

    deinit {
        if let converter { AudioConverterDispose(converter) }
    }

    func convert(
        frameCount: AVAudioFrameCount,
        from input: UnsafePointer<AudioBufferList>,
        to output: UnsafeMutablePointer<AudioBufferList>
    ) -> OSStatus {
        guard let converter else { return kAudio_ParamError }
        return AudioConverterConvertComplexBuffer(converter, frameCount, input, output)
    }
}

private extension AVAudioSession {
    var xauxatSupportsVoiceProcessing: Bool {
        category == .playAndRecord && (mode == .voiceChat || mode == .videoChat)
    }
}

private extension AVAudioFormat {
    // WebRTC uses mono or stereo PCM even when the hardware mixer has more channels.
    var xauxatWebRTCChannels: AVAudioChannelCount { min(2, channelCount) }

    var xauxatIsUsable: Bool {
        sampleRate > 0 && sampleRate.isFinite && channelCount > 0
    }
}
