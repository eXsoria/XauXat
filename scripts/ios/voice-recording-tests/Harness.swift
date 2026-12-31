import SwiftUI
import AVFoundation
import OSLog

let MAX_VOICE_MESSAGE_LENGTH: TimeInterval = CommandLine.arguments.contains("short-limit") ? 6
    : CommandLine.arguments.contains("resume-limit") ? 20 : 120
let logger = Logger(subsystem: "pt.exsoria.voice-harness", category: "recording")
func getAppFilePath(_ name: String) -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(name) }
func excludeFromSystemBackup(_ url: URL) -> Bool { true }
func generateNewFileName(_ prefix: String, _ suffix: String) -> String { prefix + "." + suffix }
func removeFile(_ name: String) { try? FileManager.default.removeItem(at: getAppFilePath(name)) }
/// Where the audio data starts in a recording. AVFoundation reserves about
/// 24 KB ahead of it; a finished voice message must not carry that space.
func audioDataOffset(_ url: URL) -> Int {
    guard let data = try? Data(contentsOf: url) else { return -1 }
    var position = 0
    while position + 8 <= data.count {
        let size = data[position..<(position + 4)].reduce(0) { $0 << 8 | Int($1) }
        if String(decoding: data[(position + 4)..<(position + 8)], as: UTF8.self) == "mdat" { return position }
        guard size >= 8 else { return -1 }
        position += size
    }
    return -1
}
func fileSize(_ url: URL) -> Int64? { (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) }
struct CryptoFile {
    var filePath: String
    var cryptoArgs: Int? = nil
    static func plain(_ name: String) -> Self { Self(filePath: name) }
}
func readCryptoFile(path: String, cryptoArgs: Int) throws -> Data { try Data(contentsOf: URL(fileURLWithPath: path)) }
enum AppDelegate {
    static func keepScreenOn(_ value: Bool) { UIApplication.shared.isIdleTimerDisabled = value }
}
enum VoiceMessageRecordingState { case noRecording, recording, finished }
enum VoiceMaskingState: Equatable { case unavailable, available, processing, applied(XauXatVoiceMaskPreset) }
enum XauXatVoiceMaskPreset: String {
    case veil, stealth
    var name: String { "Veil" }
    var requiresPlus: Bool { false }
    static let defaultPreferenceKey = "voice-mask"
}
enum Feature { case voice, advancedVoiceMasking }
class XauXatPlusEntitlements: ObservableObject {
    static let shared = XauXatPlusEntitlements()
    func isAuthorized(for feature: Feature) -> Bool { false }
}
func hideKeyboard() { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
class ChatModel: ObservableObject {
    var chatId: String? = "chat"
    @Published var stopPreviousRecPlay: URL?
    var draft: ComposeState?
    var draftChatId: String?
}
struct ChatInfo {
    let id = "chat"
    enum ShowEnableVoiceMessagesAlert { case other }
    var sendMsgEnabled = true
    func featureEnabled(_ feature: Feature) -> Bool { true }
    func groupChatScope() -> Int? { nil }
}
struct Chat { var chatInfo = ChatInfo(); var id: String { chatInfo.id } }
func draftChatId(_ id: String, _ scope: Int?) -> String { id }
enum ComposePreview { case noPreview, voicePreview(recordingFileName: String, duration: Int) }
enum ContextItem: Equatable { case noContextItem, reportedItem }
struct FixtureLiveMessage { var sentMsg: String? }
struct ComposeState {
    var preview = ComposePreview.noPreview
    var voiceMessageRecordingState = VoiceMessageRecordingState.noRecording
    var voiceMaskingState = VoiceMaskingState.unavailable
    var voiceListenOnce = false
    var voicePreview: Bool { voiceMessageRecordingFileName != nil }
    var inProgress = false
    var message = ""
    var editing = false
    var forwarding = false
    var progressByTimeout = false
    var liveMessage: FixtureLiveMessage?
    var contextItem = ContextItem.noContextItem
    var placeholder: String { "Message" }
    var noPreview: Bool { if case .noPreview = preview { return true }; return false }
    var voiceMessageRecordingFileName: String? { if case let .voicePreview(name, _) = preview { return name }; return nil }
    func copy(preview: ComposePreview? = nil, voiceMessageRecordingState: VoiceMessageRecordingState? = nil, voiceMaskingState: VoiceMaskingState? = nil) -> Self {
        var result = self
        if let preview { result.preview = preview }
        if let voiceMessageRecordingState { result.voiceMessageRecordingState = voiceMessageRecordingState }
        if let voiceMaskingState { result.voiceMaskingState = voiceMaskingState }
        return result
    }
}
struct ThemeColors { let primary = Color.accentColor; let secondary = Color.secondary; let sentMessage = Color(uiColor: .secondarySystemBackground); let background = Color(uiColor: .systemBackground) }
class AppTheme: ObservableObject { let colors = ThemeColors(); let appColors = ThemeColors() }
class AlertManager {
    static let shared = AlertManager()
    func showAlert(_ alert: Alert) {}
    func showAlertMsg(title: LocalizedStringKey, message: String) {}
}
struct XauXatVoiceMaskPickerView: View {
    let recordingURL: URL
    let initialPreset: XauXatVoiceMaskPreset
    let onApply: (XauXatVoiceMaskPreset, Bool) -> Void
    var body: some View { Text("Mask picker") }
}

@main struct VoiceHarness: App {
    @StateObject var chatModel = ChatModel()
    @StateObject var theme = AppTheme()
    var body: some Scene {
        WindowGroup {
            HarnessView()
                .environmentObject(chatModel)
                .environmentObject(theme)
                .environmentObject(XauXatPlusEntitlements.shared)
                .environment(\.sizeCategory, CommandLine.arguments.contains("large-text") ? .accessibilityExtraExtraExtraLarge : .large)
                .preferredColorScheme(CommandLine.arguments.contains("dark") ? .dark : .light)
        }
    }
}

struct HarnessView: View {
    @EnvironmentObject var chatModel: ChatModel
    @State var chat = Chat()
    @State var composeState = ComposeState()
    @State var expressionLibrary: XauXatExpressionLibrary?
    @State var showExpressions = false
    @State var expressionKind = XauXatExpressionKind.sticker
    @State var voiceSendOnFinish = false
    @State var expressionSending = false
    @State var voiceInteraction = VoiceRecordingInteraction()
    @State var audioRecorder: AudioRecorder?
    @State var voiceMessageRecordingTime: TimeInterval?
    @State var voiceRecordingLevels: [CGFloat] = []
    @State var voiceRecordingViewVisible = true
    @State var finishingVoiceFileName: String?
    @State var voiceRecordingOwner = UUID()
    let saveLastDraft = true
    @State var stopPlayback = false
    @State var sent = 0
    @State var validDuration: TimeInterval = 0
    @State var audioOffset = -1
    @State var selectedRange = NSRange()
    @State var keyboardVisible = false
    @State var keyboardHiddenDate = Date()
    @Environment(\.scenePhase) var scenePhase

    func sendMessage(ttl: Int?) {
        // Emulate the privacy prompt boundary. Release prepares a draft and
        // these tests send through the explicit composer action.
    }

    private func sendRecording(ttl: Int?) {
        audioRecorder?.stop()
        audioRecorder = nil
        if let name = composeState.voiceMessageRecordingFileName {
            validDuration = (try? AVAudioPlayer(contentsOf: getAppFilePath(name)))?.duration ?? 0
            audioOffset = audioDataOffset(getAppFilePath(name))
        }
        sent += 1
        discardVoiceMessageRecording()
    }

    private var recordingPaused: Bool {
        composeState.voiceMessageRecordingState == .finished && audioRecorder?.canResume == true
    }

    var body: some View {
        VStack(spacing: 16) {
            Text("Voice messages").font(.system(size: 20, weight: .semibold))
            VStack(spacing: 4) {
                Text("Sent \(sent)")
                Text("Phase \(String(describing: voiceInteraction.phase))").accessibilityIdentifier("voice.phase")
                Text("Duration \(String(format: "%.2f", voiceMessageRecordingTime ?? 0))").accessibilityIdentifier("voice.duration")
                Text("Playable \(String(format: "%.2f", validDuration))").accessibilityIdentifier("voice.playable")
                Text(verbatim: "Audio at \(audioOffset)").accessibilityIdentifier("voice.audioOffset")
                Text("Error \(audioRecorder?.preparationError ?? "none")")
                    .lineLimit(3)
                    .accessibilityIdentifier("voice.error")
            }
            .font(.system(size: 12))
            Spacer()
            Button("Open expressions") {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                expressionLibrary = try? XauXatExpressionLibrary(directory: folder, key: Data(repeating: 42, count: 32))
                showExpressions = true
            }
            .accessibilityIdentifier("voice.expressions")
            .disabled(voiceInteraction.active || !composeState.noPreview)
            if showExpressions, let library = expressionLibrary {
                XauXatExpressionsView(library: library, kind: $expressionKind, allowStickers: true, allowSounds: true,
                                      allowPlayback: !voiceInteraction.active, close: closeExpressions) { _, _ in }
                    .frame(height: 320)
            }
            if composeState.voiceMessageRecordingState == .finished, let name = composeState.voiceMessageRecordingFileName {
                ComposeVoiceView(recordingFileName: name, recordingTime: $voiceMessageRecordingTime, recordingState: $composeState.voiceMessageRecordingState, maskingState: $composeState.voiceMaskingState, recordingLevels: voiceRecordingLevels, resumeRecording: recordingPaused ? resumeVoiceMessageRecording : nil, sendPausedRecording: recordingPaused ? { sendRecording(ttl: nil) } : nil, applyVoiceMask: { _, _ in }, cancelVoiceMessage: { _ in
                    // A deleted preview must not leave stale playable-duration
                    // telemetry for the next clip. Sending keeps its own proof.
                    validDuration = 0
                    discardVoiceMessageRecording()
                }, cancelEnabled: true, stopPlayback: $stopPlayback)
            }
            if !recordingPaused {
                SendMessageView(
                    composeState: $composeState,
                    selectedRange: $selectedRange,
                    sendMessage: { sendRecording(ttl: $0) },
                    sendLiveMessage: {},
                    updateLiveMessage: {},
                    voiceInteraction: voiceInteraction,
                    voiceRecordingTime: voiceMessageRecordingTime ?? 0,
                    voiceRecordingLevels: voiceRecordingLevels,
                    startVoiceMessageRecording: beginVoiceMessageRecording,
                    moveVoiceMessageRecording: moveVoiceMessageRecording,
                    releaseVoiceMessageRecording: releaseVoiceMessageRecording,
                    cancelVoiceMessageTouch: cancelVoiceMessageTouch,
                    discardVoiceMessageRecording: discardVoiceMessageRecording,
                    finishVoiceMessageRecording: finishVoiceMessageRecording,
                    onMediaAdded: { _ in },
                    keyboardVisible: $keyboardVisible,
                    keyboardHiddenDate: $keyboardHiddenDate
                )
            }
        }
        .padding()
        .onChange(of: composeState.voiceMessageRecordingState) { state in
            if state == .finished, let name = composeState.voiceMessageRecordingFileName {
                validDuration = (try? AVAudioPlayer(contentsOf: getAppFilePath(name)))?.duration ?? 0
                audioOffset = audioDataOffset(getAppFilePath(name))
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background { finishVoiceMessageRecording() }
        }
    }
}
