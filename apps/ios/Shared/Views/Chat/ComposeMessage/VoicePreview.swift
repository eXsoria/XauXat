import AVFoundation
import SwiftUI
import SimpleXChat

// A preview never owns the composer's draft. Only the test clip created here
// is deleted when the sheet closes.
@MainActor
final class XauXatVoicePreview: NSObject, ObservableObject, AVAudioRecorderDelegate {
    enum Effect: Equatable {
        case original
        case filtered(XauXatVoiceMaskPreset, XauXatCallAmbience)
    }

    @Published private(set) var active: Effect?
    @Published private(set) var rendering = false
    @Published private(set) var requesting = false
    @Published private(set) var recording = false
    @Published private(set) var sample: URL?
    @Published var errorMessage: String?

    private var operation = UUID()
    private var worker: Task<Data, Error>?
    private var player: AudioPlayer?
    private var recorder: AVAudioRecorder?
    private var recordingEffect: Effect?

    func toggle(_ url: URL, effect: Effect) {
        let wasActive = active == effect
        stop()
        guard !wasActive, !recording, ChatModel.shared.activeCall == nil else { return }
        ChatModel.shared.stopPreviousRecPlay = nil
        let id = operation
        active = effect
        rendering = true
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            switch effect {
            case .original:
                return try Data(contentsOf: url, options: .mappedIfSafe)
            case let .filtered(preset, ambience):
                return try XauXatVoiceMask.previewData(from: url, preset: preset, ambience: ambience)
            }
        }
        worker = task
        Task { [weak self] in
            let result = await task.result
            guard let self, self.operation == id else { return }
            self.worker = nil
            self.rendering = false
            guard UIApplication.shared.applicationState == .active, ChatModel.shared.activeCall == nil else {
                self.stop()
                return
            }
            do {
                let data = try result.get()
                let audio = AudioPlayer(onTimer: { _ in }, onFinishPlayback: { [weak self] in
                    guard self?.operation == id else { return }
                    self?.stop()
                })
                guard audio.start(data: data) else { throw XauXatVoiceMaskError.renderingFailed }
                self.player = audio
            } catch {
                self.stop()
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func stop() {
        operation = UUID()
        worker?.cancel()
        worker = nil
        player?.stop()
        player = nil
        active = nil
        rendering = false
    }

    func record(_ effect: Effect) {
        guard !requesting, !recording, ChatModel.shared.activeCall == nil else { return }
        clear()
        ChatModel.shared.stopPreviousRecPlay = nil
        let id = operation
        requesting = true
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            Task { @MainActor in
                guard let self, self.operation == id else { return }
                self.requesting = false
                guard granted else {
                    self.errorMessage = NSLocalizedString("Allow microphone access in Settings to test your voice.", comment: "Voice test")
                    return
                }
                guard UIApplication.shared.applicationState != .background, ChatModel.shared.activeCall == nil else { return }
                self.startRecording(effect)
            }
        }
    }

    func selectionChanged(_ effect: Effect) {
        if recording {
            recordingEffect = effect
        } else if requesting {
            clear()
        } else {
            stop()
        }
    }

    private func startRecording(_ effect: Effect) {
        let session = AVAudioSession.sharedInstance()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("voice-test-\(UUID().uuidString).m4a")
        do {
            try session.setCategory(.playAndRecord, options: .defaultToSpeaker)
            try session.setActive(true)
            let mic = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000
            ])
            mic.delegate = self
            guard mic.prepareToRecord() else { throw XauXatVoiceMaskError.renderingFailed }
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
            guard mic.record(forDuration: 5) else { throw XauXatVoiceMaskError.renderingFailed }
            recorder = mic
            recordingEffect = effect
            recording = true
        } catch {
            try? FileManager.default.removeItem(at: url)
            releaseMicrophone()
            errorMessage = error.localizedDescription
        }
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.recorder === recorder else { return }
            self.finishRecording(success: flag)
        }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, self.recorder === recorder else { return }
            self.finishRecording(success: false)
        }
    }

    func finishRecording(success: Bool = true) {
        guard let mic = recorder, let effect = recordingEffect else { return }
        let url = mic.url
        releaseMicrophone()
        guard success, let clip = try? AVAudioPlayer(contentsOf: url), clip.duration >= 0.3 else {
            try? FileManager.default.removeItem(at: url)
            errorMessage = NSLocalizedString("Record a short phrase and try again.", comment: "Voice test")
            return
        }
        sample = url
        toggle(url, effect: effect)
    }

    private func releaseMicrophone() {
        recorder?.delegate = nil
        recorder?.stop()
        recorder = nil
        recordingEffect = nil
        recording = false
        if ChatModel.shared.activeCall == nil {
            try? AVAudioSession.sharedInstance().setCategory(.soloAmbient)
        }
    }

    func clear() {
        stop()
        requesting = false
        if let url = recorder?.url {
            releaseMicrophone()
            try? FileManager.default.removeItem(at: url)
        }
        if let sample { try? FileManager.default.removeItem(at: sample) }
        sample = nil
    }
}

struct VoicePreviewLifecycle: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var model: ChatModel
    @ObservedObject var preview: XauXatVoicePreview

    func body(content: Content) -> some View {
        content
            .alert("Unable to preview voice", isPresented: Binding(
                get: { preview.errorMessage != nil },
                set: { if !$0 { preview.errorMessage = nil } }
            )) {
                Button("OK") { preview.errorMessage = nil }
            } message: { Text(preview.errorMessage ?? "") }
            .onDisappear { preview.clear() }
            .onChange(of: scenePhase) { phase in
                if phase == .background || (phase == .inactive && !preview.requesting) { preview.clear() }
            }
            .onChange(of: model.activeCall != nil) { if $0 { preview.clear() } }
            .onChange(of: model.currentUser?.userId) { _ in preview.clear() }
            .onChange(of: model.stopPreviousRecPlay) { if $0 != nil { preview.clear() } }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
                if note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
                    preview.clear()
                }
            }
    }
}

struct XauXatVoiceTestSection: View {
    let preset: XauXatVoiceMaskPreset
    let ambience: XauXatCallAmbience
    @StateObject private var preview = XauXatVoicePreview()
    @EnvironmentObject private var model: ChatModel

    var body: some View {
        Section {
            if preview.recording {
                Button { preview.finishRecording() } label: {
                    Label("Stop and listen", systemImage: "stop.circle.fill").foregroundColor(.red)
                }
                .accessibilityIdentifier("voice.test.finish")
            } else {
                if let sample = preview.sample {
                    listen(sample, .filtered(preset, ambience), "Listen with filter", "waveform", "voice.test.filtered")
                    listen(sample, .original, "Listen to original", "play.fill", "voice.test.original")
                }
                Button {
                    preview.record(.filtered(preset, ambience))
                } label: {
                    Label(preview.sample == nil ? "Record a sample" : "Record again", systemImage: "mic.fill")
                }
                .accessibilityIdentifier("voice.test.record")
                .disabled(preview.requesting || model.activeCall != nil)
            }
        } header: {
            Text("Try your voice")
        } footer: {
            Text("Record up to 5 seconds to hear the filter. Your sample stays on this device and is deleted when you leave.")
        }
        .onChange(of: preset) { _ in selectionChanged() }
        .onChange(of: ambience) { _ in selectionChanged() }
        .modifier(VoicePreviewLifecycle(preview: preview))
    }

    private func selectionChanged() {
        preview.selectionChanged(.filtered(preset, ambience))
    }

    private func listen(_ url: URL, _ effect: XauXatVoicePreview.Effect, _ label: LocalizedStringKey,
                        _ icon: String, _ identifier: String) -> some View {
        let active = preview.active == effect
        return Button {
            preview.toggle(url, effect: effect)
        } label: {
            HStack {
                Label(active ? "Stop preview" : label, systemImage: active ? "stop.fill" : icon)
                Spacer()
                if active && preview.rendering { ProgressView() }
            }
        }
        .accessibilityIdentifier(identifier)
    }
}
