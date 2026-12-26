//
//  AudioRecPlay.swift
//  SimpleX (iOS)
//
//  Created by Evgeny on 19/11/2022.
//  Copyright © 2022 SimpleX Chat. All rights reserved.
//

import Foundation
import AVFoundation
import SwiftUI
import XauXatCore

enum XauXatVoiceMaskError: LocalizedError {
    case emptyRecording
    case renderingFailed

    var errorDescription: String? {
        switch self {
        case .emptyRecording:
            return NSLocalizedString("The recording is empty.", comment: "voice masking error")
        case .renderingFailed:
            return NSLocalizedString("The voice mask could not be applied.", comment: "voice masking error")
        }
    }
}

enum XauXatVoiceMaskPreset: String, CaseIterable, Identifiable {
    case veil
    case alloy
    case hollow
    case wisp
    case stealth

    static let defaultPreferenceKey = "xauxat.voiceMask.defaultPreset"

    var id: String { rawValue }

    var name: String {
        switch self {
        case .veil: return NSLocalizedString("Veil", comment: "free voice masking preset name")
        case .alloy: return NSLocalizedString("Alloy", comment: "Plus voice masking preset name")
        case .hollow: return NSLocalizedString("Hollow", comment: "Plus voice masking preset name")
        case .wisp: return NSLocalizedString("Wisp", comment: "Plus voice masking preset name")
        case .stealth: return NSLocalizedString("Stealth", comment: "LLVC voice masking preset name")
        }
    }

    var detail: String {
        switch self {
        case .veil: return NSLocalizedString("Low and discreet", comment: "voice masking preset description")
        case .alloy: return NSLocalizedString("Bright and metallic", comment: "voice masking preset description")
        case .hollow: return NSLocalizedString("Deep and distant", comment: "voice masking preset description")
        case .wisp: return NSLocalizedString("Light and airy", comment: "voice masking preset description")
        case .stealth: return NSLocalizedString("Neural voice transformation on this device", comment: "LLVC voice masking preset description")
        }
    }

    var requiresPlus: Bool {
        if self == .stealth { return false }
        return self != .veil
    }

    var pitch: Float {
        switch self {
        case .veil: return -420
        case .alloy: return 320
        case .hollow: return -700
        case .wisp: return 610
        case .stealth: return 0
        }
    }
}

// Give the transformed speech 4 dB of gain while leaving headroom for ambience.
func xauXatBoostMaskedVoice(_ sample: Float) -> Float {
    let amplified = sample * 1.585
    let magnitude = abs(amplified)
    let knee: Float = 0.70
    guard magnitude > knee else { return amplified }
    let excess = magnitude - knee
    let limited = knee + 0.20 * excess / (0.20 + excess)
    return amplified < 0 ? -limited : limited
}

/// The AAC configuration of a voice message as it is recorded, and of a masked
/// one as it is rendered. A recording resumed after a pause is joined by
/// AVFoundation, which re-encodes it with its own M4A preset when it refuses
/// a packet copy.
enum XauXatVoiceEncoding {
    /// 28 kbps is the lowest target at which the system encoder keeps the
    /// whole 8 kHz band of a 16 kHz mono recording. Below it the band narrows:
    /// about 7.1 kHz at 24 kbps and 6 kHz at 20 kbps. The encoder refuses that
    /// target for other formats, which keep the earlier 32 kbps.
    static func bitRate(sampleRate: Double, channels: AVAudioChannelCount) -> Int {
        sampleRate == 16000 && channels == 1 ? 28_000 : 32_000
    }

    static func settings(sampleRate: Double, channels: AVAudioChannelCount) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVEncoderBitRateKey: bitRate(sampleRate: sampleRate, channels: channels),
            AVEncoderBitRateStrategyKey: AVAudioBitRateStrategy_VariableConstrained,
            AVNumberOfChannelsKey: channels
        ]
    }
}

/// AVFoundation reserves about 24 KB between the index and the audio of every
/// M4A it writes, whatever the length of the recording. This removes that
/// space. No sample is decoded, encoded or moved relative to the others.
enum XauXatM4APadding {
    private struct Box {
        let type: String
        let start: Int
        let size: Int
        var end: Int { start + size }
    }

    /// The file without its top-level `free` and `skip` boxes ahead of the
    /// audio, with every chunk offset moved back by what was removed. Nil
    /// when there is nothing to remove, or when the layout is not the plain
    /// one written for a recording (fragments, 64-bit box sizes, metadata
    /// with offsets of its own): such a file is left as it is.
    static func removing(from file: Data) -> Data? {
        var bytes = [UInt8](file)
        guard let top = boxes(bytes, from: 0, to: bytes.count), top.first?.type == "ftyp",
              top.allSatisfy({ ["ftyp", "moov", "free", "skip", "wide", "mdat"].contains($0.type) }) else { return nil }
        let index = top.filter { $0.type == "moov" }, audio = top.filter { $0.type == "mdat" }
        guard index.count == 1, audio.count == 1, let moov = index.first, let mdat = audio.first else { return nil }
        let padding = top.filter { ($0.type == "free" || $0.type == "skip") && $0.start < mdat.start }
        let removed = padding.reduce(0) { $0 + $1.size }
        guard removed > 0, let tables = offsetTables(bytes, in: moov), tables.contains(where: { $0.count > 0 }) else { return nil }
        for table in tables {
            for entry in 0..<table.count {
                let position = table.start + entry * table.width
                let offset = read(bytes, at: position, width: table.width)
                // Every chunk is audio data, and all of the padding precedes it.
                guard offset >= mdat.start + 8, offset < mdat.end else { return nil }
                write(offset - removed, to: &bytes, at: position, width: table.width)
            }
        }
        var result = Data(capacity: bytes.count - removed)
        var position = 0
        for box in padding {
            result.append(contentsOf: bytes[position..<box.start])
            position = box.end
        }
        result.append(contentsOf: bytes[position...])
        return result
    }

    /// Replaces the file with its smaller copy if `accept` approves that copy.
    /// The copy keeps the file's protection class. Returns the number of
    /// bytes saved; zero leaves the file untouched.
    @discardableResult
    static func strip(_ url: URL, accept: (URL) -> Bool) -> Int {
        guard let original = try? Data(contentsOf: url), let compact = removing(from: original) else { return 0 }
        let protection = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.protectionKey] as? FileProtectionType
        // Only read back by `accept`. In the temporary directory the system reclaims it
        // if the process ends before the `defer` below runs.
        let candidate = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-compact.m4a")
        defer { try? FileManager.default.removeItem(at: candidate) }
        do {
            try compact.write(to: candidate, options: writingOptions(protection))
            keep(protection, on: candidate)
            guard accept(candidate) else { return 0 }
            // An atomic write keeps the original if the replacement fails.
            try compact.write(to: url, options: writingOptions(protection).union(.atomic))
            keep(protection, on: url)
            return original.count - compact.count
        } catch {
            return 0
        }
    }

    /// Covers a protection class that has no writing option.
    private static func keep(_ protection: FileProtectionType?, on url: URL) {
        guard let protection else { return }
        try? FileManager.default.setAttributes([.protectionKey: protection], ofItemAtPath: url.path)
    }

    private static func writingOptions(_ protection: FileProtectionType?) -> Data.WritingOptions {
        switch protection {
        case FileProtectionType.complete: return .completeFileProtection
        case FileProtectionType.completeUnlessOpen: return .completeFileProtectionUnlessOpen
        case FileProtectionType.completeUntilFirstUserAuthentication: return .completeFileProtectionUntilFirstUserAuthentication
        case FileProtectionType.none: return .noFileProtection
        default: return []
        }
    }

    private static func boxes(_ bytes: [UInt8], from start: Int, to end: Int) -> [Box]? {
        var result: [Box] = []
        var position = start
        while position < end {
            guard position + 8 <= end else { return nil }
            let size = read(bytes, at: position, width: 4)
            // Sizes 0 (to the end of the file) and 1 (64-bit) are not written for a recording.
            guard size >= 8, position + size <= end else { return nil }
            let type = String(decoding: bytes[(position + 4)..<(position + 8)], as: UTF8.self)
            result.append(Box(type: type, start: position, size: size))
            position += size
        }
        return result
    }

    private static func offsetTables(_ bytes: [UInt8], in moov: Box) -> [(start: Int, count: Int, width: Int)]? {
        var tables: [(start: Int, count: Int, width: Int)] = []
        func children(_ box: Box, _ type: String) -> [Box]? {
            boxes(bytes, from: box.start + 8, to: box.end)?.filter { $0.type == type }
        }
        guard let tracks = children(moov, "trak") else { return nil }
        for track in tracks {
            guard let media = children(track, "mdia")?.first, let information = children(media, "minf")?.first,
                  let samples = children(information, "stbl")?.first,
                  let entries = boxes(bytes, from: samples.start + 8, to: samples.end) else { return nil }
            for box in entries where box.type == "stco" || box.type == "co64" {
                let width = box.type == "stco" ? 4 : 8
                guard box.size >= 16 else { return nil }
                let count = read(bytes, at: box.start + 12, width: 4)
                guard 16 + count * width <= box.size else { return nil }
                tables.append((box.start + 16, count, width))
            }
        }
        return tables
    }

    private static func read(_ bytes: [UInt8], at position: Int, width: Int) -> Int {
        bytes[position..<(position + width)].reduce(0) { $0 << 8 | Int($1) }
    }

    private static func write(_ value: Int, to bytes: inout [UInt8], at position: Int, width: Int) {
        for index in 0..<width {
            bytes[position + index] = UInt8(truncatingIfNeeded: value >> (8 * (width - 1 - index)))
        }
    }
}

struct XauXatVoiceMask {
    private static let renderBufferSize: AVAudioFrameCount = 4096

    static func apply(to recordingURL: URL, preset: XauXatVoiceMaskPreset?, ambience: XauXatCallAmbience = .off, declaredDuration: TimeInterval = 0) throws {
        let maskedURL = recordingURL.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString)-masked.m4a")
        defer { try? FileManager.default.removeItem(at: maskedURL) }
        try render(from: recordingURL, to: maskedURL, preset: preset, ambience: ambience)
        AudioPlayer.removeContainerPadding(at: maskedURL)

        guard AudioPlayer.hasPlayableVoiceMessage(at: maskedURL, declaredDuration: declaredDuration) else {
            throw XauXatVoiceMaskError.renderingFailed
        }
        // Keep the existing draft if the validated output cannot be committed.
        try Data(contentsOf: maskedURL).write(to: recordingURL, options: [.atomic, .completeFileProtection])
        _ = excludeFromSystemBackup(recordingURL)
    }

    static func previewData(from recordingURL: URL, preset: XauXatVoiceMaskPreset, ambience: XauXatCallAmbience = .off) throws -> Data {
        let previewURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("xauxat-voice-preview-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: previewURL) }
        try render(from: recordingURL, to: previewURL, preset: preset, ambience: ambience)
        return try Data(contentsOf: previewURL, options: .mappedIfSafe)
    }

    private static func render(from recordingURL: URL, to outputURL: URL, preset: XauXatVoiceMaskPreset?, ambience: XauXatCallAmbience = .off) throws {
        let sourceFile = try AVAudioFile(forReading: recordingURL)
        guard sourceFile.length > 0 else { throw XauXatVoiceMaskError.emptyRecording }

        let renderFormat = sourceFile.processingFormat
        var maskedFile: AVAudioFile? = try AVAudioFile(
            forWriting: outputURL,
            settings: XauXatVoiceEncoding.settings(sampleRate: renderFormat.sampleRate, channels: renderFormat.channelCount),
            commonFormat: renderFormat.commonFormat,
            interleaved: renderFormat.isInterleaved
        )
        if preset == .stealth {
            guard let maskedFile else { throw XauXatVoiceMaskError.renderingFailed }
            try XauXatLLVCCapture.renderRecording(sourceFile, to: maskedFile, ambience: ambience)
        } else {
            try renderPitch()
        }
        if #available(iOS 18, *) { maskedFile?.close() }
        maskedFile = nil
        let sourceDuration = Double(sourceFile.length) / renderFormat.sampleRate
        guard let rendered = try? AVAudioPlayer(contentsOf: outputURL),
              rendered.duration >= max(0.001, sourceDuration - 0.128) else {
            throw XauXatVoiceMaskError.renderingFailed
        }
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: outputURL.path)
        _ = excludeFromSystemBackup(outputURL)

        func renderPitch() throws {
            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            let timePitch = AVAudioUnitTimePitch()
            let ambienceMixer = ambience == .off ? nil : XauXatCallAmbienceMixer(sampleRate: renderFormat.sampleRate)
            engine.attach(player)
            if let preset {
                timePitch.pitch = preset.pitch
                engine.attach(timePitch)
                engine.connect(player, to: timePitch, format: renderFormat)
                engine.connect(timePitch, to: engine.mainMixerNode, format: renderFormat)
            } else {
                engine.connect(player, to: engine.mainMixerNode, format: renderFormat)
            }
            try engine.enableManualRenderingMode(
                .offline,
                format: renderFormat,
                maximumFrameCount: renderBufferSize
            )

            guard let renderBuffer = AVAudioPCMBuffer(
                pcmFormat: engine.manualRenderingFormat,
                frameCapacity: renderBufferSize
            ) else {
                throw XauXatVoiceMaskError.renderingFailed
            }

            player.scheduleFile(sourceFile, at: nil)
            try engine.start()
            player.play()

            var stalledRenderAttempts = 0
            while engine.manualRenderingSampleTime < sourceFile.length {
                try Task.checkCancellation()
                let remainingFrames = sourceFile.length - engine.manualRenderingSampleTime
                let framesToRender = min(renderBufferSize, AVAudioFrameCount(remainingFrames))

                switch try engine.renderOffline(framesToRender, to: renderBuffer) {
                case .success:
                    if preset != nil, let samples = renderBuffer.floatChannelData {
                        for channel in 0..<Int(renderFormat.channelCount) {
                            for frame in 0..<Int(renderBuffer.frameLength) {
                                samples[channel][frame] = xauXatBoostMaskedVoice(samples[channel][frame])
                            }
                        }
                    }
                    try ambienceMixer?.mix(into: renderBuffer, selection: ambience, remainingFrames: remainingFrames)
                    try maskedFile?.write(from: renderBuffer)
                    stalledRenderAttempts = 0
                case .insufficientDataFromInputNode, .cannotDoInCurrentContext:
                    stalledRenderAttempts += 1
                    if stalledRenderAttempts > 20 {
                        throw XauXatVoiceMaskError.renderingFailed
                    }
                case .error:
                    throw XauXatVoiceMaskError.renderingFailed
                @unknown default:
                    throw XauXatVoiceMaskError.renderingFailed
                }
            }

            player.stop()
            engine.stop()
        }
    }
}

@MainActor
class AudioRecorder: NSObject, AVAudioRecorderDelegate {
    var onTimer: ((TimeInterval) -> Void)?
    var onFinishRecording: (() -> Void)?
    var onLevel: ((CGFloat) -> Void)?
    var onFinishing: (() -> Void)?
    var owner: UUID?
    var audioRecorder: AVAudioRecorder?
    var recordingTimer: Timer?
    private var ownsAudioSession = false
    private var recordingFileName: String?
    private var segmentFileName: String?
    private var pendingSegments: [URL] = []
    private var segmentOffset: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var cancelled = false
    private(set) var preparationError: String?
    private var operation = UUID()
    private var finalizationTask: Task<Void, Error>?
    private var exporter: AVAssetExportSession?

    // A draft can be reopened while its final segment is being joined. Keep
    // ownership here until the canonical, playable file is ready.
    private static var pendingRecorders: [String: AudioRecorder] = [:]
    static func pending(_ fileName: String) -> AudioRecorder? { pendingRecorders[fileName] }
    var canResume: Bool { !cancelled && recordingFileName != nil && finalizationTask == nil && pendingSegments.isEmpty && duration < MAX_VOICE_MESSAGE_LENGTH }

    init(onTimer: @escaping (TimeInterval) -> Void, onFinishRecording: @escaping () -> Void, onLevel: ((CGFloat) -> Void)? = nil, onFinishing: (() -> Void)? = nil) {
        self.onTimer = onTimer
        self.onFinishRecording = onFinishRecording
        self.onLevel = onLevel
        self.onFinishing = onFinishing
        super.init()
    }

    enum StartError {
        case permission
        case error(String)
        case cancelled
    }

    private enum RecordingError: LocalizedError {
        case unavailable, incompleteCapture

        var errorDescription: String? {
            switch self {
            case .unavailable:
                NSLocalizedString("Unable to prepare the voice recording. Please try again.", comment: "voice recording export error")
            case .incompleteCapture:
                NSLocalizedString("The microphone did not capture the full recording. Check your audio input and record again.", comment: "voice capture error")
            }
        }
    }

    func start(fileName: String, shouldStart: () -> Bool = { true }) async -> StartError? {
        let allowed = await checkPermission()
        guard shouldStart(), !cancelled, !Task.isCancelled else { return .cancelled }
        guard allowed else { return .permission }
        recordingFileName = fileName
        do {
            try startSegment(fileName)
            return nil
        } catch {
            stop()
            logger.error("AudioRecorder start error \(error.localizedDescription)")
            return .error(error.localizedDescription)
        }
    }

    private func startSegment(_ fileName: String) throws {
        let av = AVAudioSession.sharedInstance()
        try av.setCategory(.playAndRecord, options: .defaultToSpeaker)
        ownsAudioSession = true
        try av.setActive(true)
        segmentFileName = fileName
        segmentOffset = duration
        let recorder = try AVAudioRecorder(url: getAppFilePath(fileName), settings: XauXatVoiceEncoding.settings(sampleRate: 16000, channels: 1))
        audioRecorder = recorder
        recorder.delegate = self
        recorder.isMeteringEnabled = true
        guard recorder.record(forDuration: MAX_VOICE_MESSAGE_LENGTH - duration) else { throw RecordingError.unavailable }
        startTimer()
    }

    // Closing AAC writes its container header. AVAudioRecorder.pause() leaves
    // an unfinished M4A that AVAudioPlayer cannot preview.
    func pause() -> Task<Void, Error> {
        if let finalizationTask { return finalizationTask }
        closeSegment()
        guard let fileName = recordingFileName, !cancelled else {
            return Task { throw CancellationError() }
        }
        preparationError = nil
        Self.pendingRecorders[fileName] = self
        let request = operation
        let task = Task { @MainActor [self] in
            defer { finalizationTask = nil }
            do {
                try await joinSegments(fileName: fileName, request: request)
                guard operation == request, !cancelled else { throw CancellationError() }
                AudioPlayer.removeContainerPadding(at: getAppFilePath(fileName))
                guard duration < VoiceRecordingInteraction.minimumRecordingDuration ||
                      AudioPlayer.hasPlayableVoiceMessage(at: getAppFilePath(fileName), declaredDuration: duration.rounded()) else {
                    throw RecordingError.incompleteCapture
                }
                if Self.pendingRecorders[fileName] === self { Self.pendingRecorders[fileName] = nil }
            } catch {
                let detail = error as NSError
                preparationError = "\(detail.domain) (\(detail.code)): \(detail.localizedDescription)"
                if let underlying = detail.userInfo[NSUnderlyingErrorKey] as? NSError {
                    preparationError! += " - \(underlying.domain) (\(underlying.code)): \(underlying.localizedDescription)"
                }
                throw error
            }
        }
        finalizationTask = task
        onFinishing?()
        return task
    }

    func resume() -> Bool {
        guard canResume, audioRecorder == nil else { return false }
        let part = generateNewFileName("voice-part-\(UUID().uuidString)", "m4a")
        do {
            try startSegment(part)
            return true
        } catch {
            closeSegment()
            if let url = pendingSegments.last, url == getAppFilePath(part) {
                pendingSegments.removeLast()
            }
            removeRecordingFile(getAppFilePath(part))
            return false
        }
    }

    private func joinSegments(fileName: String, request: UUID) async throws {
        guard !pendingSegments.isEmpty else { return }
        let canonical = getAppFilePath(fileName)
        let parts = pendingSegments
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw RecordingError.unavailable
        }
        var position = CMTime.zero
        for url in [canonical] + parts {
            let asset = AVURLAsset(url: url)
            guard let source = try await asset.loadTracks(withMediaType: .audio).first else { throw RecordingError.unavailable }
            let length = try await asset.load(.duration)
            try track.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: source, at: position)
            position = CMTimeAdd(position, length)
        }
        guard operation == request, !cancelled else { throw CancellationError() }
        // Prefer a packet copy; some OS/codec combinations advertise M4A
        // passthrough but reject the composition at export time.
        var lastError: Error = RecordingError.unavailable
        for preset in [AVAssetExportPresetPassthrough, AVAssetExportPresetAppleM4A] {
            guard let session = AVAssetExportSession(asset: composition, presetName: preset),
                  session.supportedFileTypes.contains(.m4a) else { continue }
            let output = getAppFilePath(generateNewFileName("voice-joined-\(UUID().uuidString)", "m4a"))
            defer { removeRecordingFile(output) }
            exporter = session
            defer { exporter = nil }
            session.outputURL = output
            session.outputFileType = .m4a
            session.metadata = []
            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    session.exportAsynchronously {
                        if session.status == .completed {
                            continuation.resume(returning: ())
                        } else {
                            continuation.resume(throwing: session.error ?? RecordingError.unavailable)
                        }
                    }
                }
                guard operation == request, !cancelled else { throw CancellationError() }
                guard AudioPlayer.hasPlayableVoiceMessage(at: output, declaredDuration: position.seconds.rounded()) else {
                    throw RecordingError.unavailable
                }
                // Commit through an atomic write, retaining the existing playable
                // draft if replacing it fails (for example, when storage is full).
                try Data(contentsOf: output).write(to: canonical, options: .atomic)
                for part in parts { removeRecordingFile(part) }
                pendingSegments.removeAll()
                return
            } catch {
                guard operation == request, !cancelled else { throw CancellationError() }
                lastError = error
            }
        }
        throw lastError
    }

    private func startTimer() {
        recordingTimer?.invalidate()
        AppDelegate.keepScreenOn(true)
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateRecording() }
        }
        recordingTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func updateRecording() {
        guard let recorder = audioRecorder, recorder.isRecording else { return }
        duration = min(MAX_VOICE_MESSAGE_LENGTH, max(duration, segmentOffset + recorder.currentTime))
        onTimer?(duration)
        recorder.updateMeters()
        onLevel?(CGFloat(pow(10, recorder.averagePower(forChannel: 0) / 40)))
        if duration >= MAX_VOICE_MESSAGE_LENGTH { complete() }
    }

    private func complete() {
        guard audioRecorder != nil else { return }
        let task = pause()
        Task { @MainActor [weak self] in
            do {
                try await task.value
                if self?.cancelled == false { self?.onFinishRecording?() }
            } catch {
                // The composer awaiting onFinishing offers retry or delete.
            }
        }
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.audioRecorder === recorder else { return }
            if flag { self.duration = MAX_VOICE_MESSAGE_LENGTH }
            self.complete()
        }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, self.audioRecorder === recorder else { return }
            self.complete()
        }
    }

    private func closeSegment() {
        if let recorder = audioRecorder {
            duration = min(MAX_VOICE_MESSAGE_LENGTH, max(duration, segmentOffset + recorder.currentTime))
            onTimer?(duration)
            recorder.delegate = nil
            recorder.stop()
            audioRecorder = nil
            if let name = segmentFileName, name != recordingFileName {
                pendingSegments.append(getAppFilePath(name))
            }
        }
        segmentFileName = nil
        let wasRecording = recordingTimer != nil
        recordingTimer?.invalidate()
        recordingTimer = nil
        if wasRecording { AppDelegate.keepScreenOn(false) }
        releaseAudioSession()
    }

    func stop() {
        cancelled = true
        operation = UUID()
        finalizationTask?.cancel()
        exporter?.cancelExport()
        closeSegment()
        if let name = recordingFileName, Self.pendingRecorders[name] === self { Self.pendingRecorders[name] = nil }
        recordingFileName = nil
        for part in pendingSegments { removeRecordingFile(part) }
        pendingSegments.removeAll()
    }

    private func removeRecordingFile(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    private func releaseAudioSession() {
        guard ownsAudioSession else { return }
        ownsAudioSession = false
        try? AVAudioSession.sharedInstance().setCategory(.soloAmbient)
    }

    private func checkPermission() async -> Bool {
        let av = AVAudioSession.sharedInstance()
        switch av.recordPermission {
        case .granted: return true
        case .denied: return false
        case .undetermined:
            return await withCheckedContinuation { continuation in
                av.requestRecordPermission { continuation.resume(returning: $0) }
            }
        @unknown default: return false
        }
    }
}

class AudioPlayer: NSObject, AVAudioPlayerDelegate {
    enum Speed: String {
        case normal, fast, double
        static let preferenceKey = "xauxat.voiceMessage.playbackSpeed"

        static var preferred: Self {
            Self(rawValue: UserDefaults.standard.string(forKey: preferenceKey) ?? "") ?? .normal
        }

        var rate: Float {
            switch self {
            case .normal: 1
            case .fast: 1.5
            case .double: 2
            }
        }

        var next: Self {
            switch self {
            case .normal: .fast
            case .fast: .double
            case .double: .normal
            }
        }
    }

    // Only message players opt in. Effects and unsent recordings stay at 1x.
    var messageSpeed: Speed? {
        didSet { audioPlayer?.rate = messageSpeed?.rate ?? 1 }
    }

    static func minimumVoiceMessageDuration(_ declaredDuration: TimeInterval) -> TimeInterval {
        // The duration stored with a message is rounded to seconds.
        declaredDuration > 0 ? max(0.1, declaredDuration - 1) : 0
    }

    static func hasPlayableVoiceMessage(at url: URL, declaredDuration: TimeInterval) -> Bool {
        let duration = (try? AVAudioPlayer(contentsOf: url))?.duration ?? 0
        let valid = duration > 0 && duration >= minimumVoiceMessageDuration(declaredDuration)
        #if DEBUG
        if !valid {
            logger.notice("Voice duration check rejected expected=\(declaredDuration, privacy: .public) actual=\(duration, privacy: .public)")
        }
        #endif
        return valid
    }

    /// Shrinks a finished recording to its audio and index. The smaller copy
    /// replaces it only if it has the same length and decodes to the same
    /// samples at both ends.
    static func removeContainerPadding(at url: URL) {
        guard let recording = decodedEnds(of: url) else { return }
        let saved = XauXatM4APadding.strip(url) { decodedEnds(of: $0) == recording }
        if saved > 0 { _ = excludeFromSystemBackup(url) }
    }

    /// The frame count of a recording followed by its first and last second.
    private static func decodedEnds(of url: URL) -> [Float]? {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0 else { return nil }
        let span = AVAudioFrameCount(min(file.length, AVAudioFramePosition(file.processingFormat.sampleRate)))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: span),
              buffer.floatChannelData != nil else { return nil }
        var samples = [Float(file.length)]
        for start in [0, file.length - AVAudioFramePosition(span)] {
            file.framePosition = start
            guard (try? file.read(into: buffer, frameCount: span)) != nil, buffer.frameLength > 0 else { return nil }
            samples.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        }
        return samples
    }

    var onTimer: ((TimeInterval) -> Void)?
    var onFinishPlayback: (() -> Void)?

    var audioPlayer: AVAudioPlayer?
    var playbackTimer: Timer?

    init(onTimer: @escaping ((TimeInterval) -> Void), onFinishPlayback: @escaping (() -> Void)) {
        self.onTimer = onTimer
        self.onFinishPlayback = onFinishPlayback
    }

    @discardableResult
    func start(fileSource: CryptoFile, at: TimeInterval?, minimumDuration: TimeInterval = 0) -> Bool {
        let url = getAppFilePath(fileSource.filePath)
        do {
            let player: AVAudioPlayer
            if let args = fileSource.cryptoArgs {
                let data = try readCryptoFile(path: url.path, cryptoArgs: args)
                player = try AVAudioPlayer(data: data)
            } else {
                player = try AVAudioPlayer(contentsOf: url)
            }
            guard player.duration >= minimumDuration else { return false }
            return start(player, at: at)
        } catch {
            logger.error("Voice playback could not open the attachment: \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    @discardableResult
    func start(data: Data, at: TimeInterval? = nil) -> Bool {
        guard let player = try? AVAudioPlayer(data: data) else { return false }
        return start(player, at: at)
    }

    private func start(_ player: AVAudioPlayer, at: TimeInterval?) -> Bool {
        stop()
        player.delegate = self
        if let messageSpeed {
            player.enableRate = true
            player.rate = messageSpeed.rate
        }
        if let at, at.isFinite, at >= 0, at < player.duration { player.currentTime = at }
        guard player.prepareToPlay(), activatePlayback(), player.play() else {
            Self.changeAudioSession(false)
            return false
        }
        audioPlayer = player
        AppDelegate.keepScreenOn(true)
        playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self, let player = self.audioPlayer, player.isPlaying else { return }
            self.onTimer?(player.currentTime)
        }
        return true
    }

    private func activatePlayback() -> Bool {
        Self.changeAudioSession(true)
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            return true
        } catch {
            logger.error("Voice playback could not activate the audio session: \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    func pause() {
        audioPlayer?.pause()
        AppDelegate.keepScreenOn(false)
    }

    @discardableResult
    func play() -> Bool {
        guard let player = audioPlayer, activatePlayback(), player.play() else { return false }
        AppDelegate.keepScreenOn(true)
        return true
    }

    func seek(_ to: TimeInterval) {
        if audioPlayer?.isPlaying == true {
            audioPlayer?.pause()
            audioPlayer?.currentTime = to
            audioPlayer?.play()
        } else {
            audioPlayer?.currentTime = to
        }
        self.onTimer?(to)
    }

    func stop() {
        if let player = audioPlayer {
            player.stop()
            AppDelegate.keepScreenOn(false)
            AudioPlayer.changeAudioSession(false)
        }
        audioPlayer = nil
        if let timer = playbackTimer {
            timer.invalidate()
        }
        playbackTimer = nil
    }

    static func changeAudioSession(_ playback: Bool) {
        // When there is a audio recording, setting any other category will disable sound
        if AVAudioSession.sharedInstance().category == .playAndRecord {
            return
        }
        if playback {
            if AVAudioSession.sharedInstance().category != .playback {
                logger.log("AudioSession: playback")
                try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.duckOthers])
            }
        } else {
            if AVAudioSession.sharedInstance().category != .soloAmbient {
                logger.log("AudioSession: soloAmbient")
                try? AVAudioSession.sharedInstance().setCategory(AVAudioSession.Category.soloAmbient)
            }
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        stop()
        self.onFinishPlayback?()
    }
}
