// Spec: spec/client/compose.md

import SwiftUI
import XauXatCore
import SwiftyGif
import PhotosUI
import UniformTypeIdentifiers

let MAX_NUMBER_OF_MENTIONS = 3

// Spec: spec/client/compose.md#ComposePreview
enum ComposePreview {
    case noPreview
    case linkPreview(linkPreview: LinkPreview?)
    case chatLinkPreview(chatLink: MsgChatLink, ownerSig: LinkOwnerSig?)
    case mediaPreviews(mediaPreviews: [(String, UploadContent?)])
    case voicePreview(recordingFileName: String, duration: Int)
    case filePreview(fileName: String, file: URL)
}

// Spec: spec/client/compose.md#ComposeContextItem
enum ComposeContextItem: Equatable {
    case noContextItem
    case quotedItem(chatItem: ChatItem)
    case editingItem(chatItem: ChatItem)
    case forwardingItems(chatItems: [ChatItem], fromChatInfo: ChatInfo)
}

// Spec: spec/client/compose.md#VoiceMessageRecordingState
enum VoiceMessageRecordingState {
    case noRecording
    case recording
    case finished
}

enum VoiceMaskingState: Equatable {
    case unavailable
    case available
    case processing
    case applied(XauXatVoiceMaskPreset)
}

// Spec: spec/client/compose.md#LiveMessage
struct LiveMessage {
    var chatItem: ChatItem
    var typedMsg: String
    var sentMsg: String?
}

typealias MentionedMembers = [String: CIMention]

// Spec: spec/client/compose.md#ComposeState
struct ComposeState {
    var message: String
    var parsedMessage: [FormattedText]
    var liveMessage: LiveMessage? = nil
    var preview: ComposePreview
    var contextItem: ComposeContextItem
    var voiceMessageRecordingState: VoiceMessageRecordingState
    var voiceMaskingState: VoiceMaskingState
    var voiceListenOnce = false
    var photoSendMode: XauXatPhotoSendMode = .oneTime
    var allowOneTimePhotoSave = false
    var inProgress = false
    var progressByTimeout = false
    var useLinkPreviews = true
    var mentions: MentionedMembers = [:]

    init(
        message: String = "",
        parsedMessage: [FormattedText] = [],
        liveMessage: LiveMessage? = nil,
        preview: ComposePreview = .noPreview,
        contextItem: ComposeContextItem = .noContextItem,
        voiceMessageRecordingState: VoiceMessageRecordingState = .noRecording,
        voiceMaskingState: VoiceMaskingState = .unavailable,
        voiceListenOnce: Bool = false,
        mentions: MentionedMembers = [:]
    ) {
        self.message = message
        self.parsedMessage = parsedMessage
        self.liveMessage = liveMessage
        self.preview = preview
        self.contextItem = contextItem
        self.voiceMessageRecordingState = voiceMessageRecordingState
        self.voiceMaskingState = voiceMaskingState
        self.voiceListenOnce = voiceListenOnce
        self.mentions = mentions
    }

    init(editingItem: ChatItem) {
        let text = if case let .chat(t, chatLink, _) = editingItem.content.msgContent {
            stripTextLink(t, chatLink.connLinkStr)
        } else {
            editingItem.content.text
        }
        self.message = text
        self.parsedMessage = editingItem.formattedText ?? FormattedText.plain(text)
        self.preview = chatItemPreview(chatItem: editingItem)
        self.contextItem = .editingItem(chatItem: editingItem)
        if let emc = editingItem.content.msgContent,
           case .voice = emc {
            self.voiceMessageRecordingState = .finished
        } else {
            self.voiceMessageRecordingState = .noRecording
        }
        self.voiceMaskingState = .unavailable
        self.mentions = editingItem.mentions ?? [:]
    }

    init(forwardingItems: [ChatItem], fromChatInfo: ChatInfo) {
        self.message = ""
        self.parsedMessage = []
        self.preview = .noPreview
        self.contextItem = .forwardingItems(chatItems: forwardingItems, fromChatInfo: fromChatInfo)
        self.voiceMessageRecordingState = .noRecording
        self.voiceMaskingState = .unavailable
    }

    func copy(
        message: String? = nil,
        parsedMessage: [FormattedText]? = nil,
        liveMessage: LiveMessage? = nil,
        preview: ComposePreview? = nil,
        contextItem: ComposeContextItem? = nil,
        voiceMessageRecordingState: VoiceMessageRecordingState? = nil,
        voiceMaskingState: VoiceMaskingState? = nil,
        mentions: MentionedMembers? = nil
    ) -> ComposeState {
        var result = ComposeState(
            message: message ?? self.message,
            parsedMessage: parsedMessage ?? self.parsedMessage,
            liveMessage: liveMessage ?? self.liveMessage,
            preview: preview ?? self.preview,
            contextItem: contextItem ?? self.contextItem,
            voiceMessageRecordingState: voiceMessageRecordingState ?? self.voiceMessageRecordingState,
            voiceMaskingState: voiceMaskingState ?? self.voiceMaskingState,
            voiceListenOnce: voiceListenOnce,
            mentions: mentions ?? self.mentions
        )
        if case .mediaPreviews = result.preview {
            result.photoSendMode = photoSendMode
            result.allowOneTimePhotoSave = allowOneTimePhotoSave
        }
        result.inProgress = inProgress
        result.progressByTimeout = progressByTimeout
        return result
    }

    func mentionMemberName(_ name: String) -> String {
        var n = 0
        var tryName = name
        while mentions[tryName] != nil {
            n += 1
            tryName = "\(name)_\(n)"
        }
        return tryName
    }

    var memberMentions: [String: Int64] {
        var result: [String: Int64] = [:]
        for ft in parsedMessage {
            if result.count >= MAX_NUMBER_OF_MENTIONS { break }
            if case let .mention(name) = ft.format, let id = mentions[name]?.memberRef?.groupMemberId { result[name] = id }
        }
        return result
    }

    var editing: Bool {
        switch contextItem {
        case .editingItem: return true
        default: return false
        }
    }

    var quoting: Bool {
        switch contextItem {
        case .quotedItem: return true
        default: return false
        }
    }

    var forwarding: Bool {
        switch contextItem {
        case .forwardingItems: return true
        default: return false
        }
    }

    var sendEnabled: Bool {
        switch preview {
        case let .mediaPreviews(media): return !media.isEmpty
        case .voicePreview: return voiceMessageRecordingState == .finished && voiceMaskingState != .processing
        case .chatLinkPreview: return true
        case .filePreview: return true
        default: return !whitespaceOnly || forwarding || liveMessage != nil
        }
    }

    var endLiveDisabled: Bool {
        liveMessage != nil && message.isEmpty && noPreview && !quoting
    }

    var linkPreviewAllowed: Bool {
        switch preview {
        case .chatLinkPreview: return false
        case .mediaPreviews: return false
        case .voicePreview: return false
        case .filePreview: return false
        default: return useLinkPreviews
        }
    }

    var linkPreview: LinkPreview? {
        switch preview {
        case let .linkPreview(linkPreview): return linkPreview
        default: return nil
        }
    }

    var voiceMessageRecordingFileName: String? {
        switch preview {
        case let .voicePreview(recordingFileName: recordingFileName, _): return recordingFileName
        default: return nil
        }
    }

    var noPreview: Bool {
        switch preview {
        case .noPreview: return true
        default: return false
        }
    }

    var voicePreview: Bool {
        switch preview {
        case .voicePreview: return true
        default: return false
        }
    }

    var retryableMessageDraft: Bool {
        guard liveMessage == nil, !editing, !forwarding else { return false }
        switch preview {
        case .noPreview, .linkPreview, .chatLinkPreview, .voicePreview: return true
        case .mediaPreviews, .filePreview: return false
        }
    }

    var manyMediaPreviews: Bool {
        switch preview {
        case let .mediaPreviews(mediaPreviews): return mediaPreviews.count > 1
        default: return false
        }
    }

    var attachmentDisabled: Bool {
        if editing || forwarding || liveMessage != nil || inProgress { return true }
        switch preview {
        case .noPreview: return false
        case .linkPreview: return false
        default: return true
        }
    }

    var attachmentPreview: Bool {
        switch preview {
        case .noPreview: false
        case .linkPreview: false
        case .chatLinkPreview: false
        case let .mediaPreviews(mediaPreviews): !mediaPreviews.isEmpty
        case .voicePreview: false
        case .filePreview: true
        }
    }

    var empty: Bool {
        whitespaceOnly && noPreview
    }

    var whitespaceOnly: Bool {
        message.allSatisfy { $0.isWhitespace }
    }
}

// Spec: spec/client/compose.md#chatItemPreview
func chatItemPreview(chatItem: ChatItem) -> ComposePreview {
    switch chatItem.content.msgContent {
    case .text:
        return .noPreview
    case let .link(_, preview: preview):
        return .linkPreview(linkPreview: preview)
    case let .image(_, image):
        return .mediaPreviews(mediaPreviews: [(image, nil)])
    case let .xauXatImage(_, image, _):
        return .mediaPreviews(mediaPreviews: [(image, nil)])
    case let .video(_, image, _):
        return .mediaPreviews(mediaPreviews: [(image, nil)])
    case let .voice(_, duration):
        return .voicePreview(recordingFileName: chatItem.file?.fileName ?? "", duration: duration)
    case .file:
        let fileName = chatItem.file?.fileName ?? ""
        return .filePreview(fileName: fileName, file: getAppFilePath(fileName))
    default:
        return .noPreview
    }
}

// Spec: spec/client/compose.md#UploadContent
enum UploadContent: Equatable {
    case simpleImage(image: UIImage)
    case animatedImage(image: UIImage)
    case video(image: UIImage, url: URL, duration: Int)

    var uiImage: UIImage {
        switch self {
        case let .simpleImage(image): return image
        case let .animatedImage(image): return image
        case let .video(image, _, _): return image
        }
    }

    /// `forMessage` is for a picture that will be sent in a message, which
    /// can only carry so many pixels. A wallpaper or a profile picture has
    /// its own limit and is loaded whole.
    static func loadFromURL(url: URL, forMessage: Bool = false) -> UploadContent? {
        guard let data = try? Data(contentsOf: url), let animated = UIImage(data: data) else { return nil }
        do {
            try animated.setGifFromData(data, levelOfIntegrity: 1.0)
            logger.log("UploadContent: added animated image")
            return .animatedImage(image: animated)
        } catch {
            // A still image. For a message, decode it once, no larger than it can be sent.
            guard let image = pickedImage(from: data, forMessage: forMessage) else { return nil }
            logger.log("UploadContent: added simple image")
            return .simpleImage(image: image)
        }
    }

    static func loadVideoFromURL(url: URL) -> UploadContent? {
        let asset = AVAsset(url: url)
        if let (image, duration) = asset.generatePreview() {
            return .video(image: image, url: url, duration: duration)
        }
        return nil
    }
}

struct PhotoDestination: Equatable {
    let chatId: ChatId
    let userId: Int64
    let store: XauXatStorageScope
}

extension ComposeState {
    var newPhotos: [(String, UploadContent?)]? {
        guard !editing, !forwarding, liveMessage == nil,
              case let .mediaPreviews(media) = preview, !media.isEmpty,
              media.allSatisfy({ _, content in
                  switch content {
                  case .simpleImage, .animatedImage: return true
                  default: return false
                  }
              }) else { return nil }
        return media
    }

    var canRestorePhoto: Bool {
        message.isEmpty && noPreview && contextItem == .noContextItem && liveMessage == nil && !inProgress
    }

    /// A vault has no recipient, so a one-time photo saved there could never be opened.
    func preparePhoto(_ entry: (String, UploadContent?), text: String, inVault: Bool = false) -> (CryptoFile, MsgContent)? {
        let (preview, upload) = entry
        let image: UIImage
        let animated: Bool
        switch upload {
        case let .simpleImage(value):
            image = value
            animated = false
        case let .animatedImage(value):
            image = value
            animated = true
        default: return nil
        }
        if inVault || photoSendMode == .normal {
            guard let file = animated ? saveAnimImage(image) : saveImage(image) else { return nil }
            return (file, .image(text: text, image: preview))
        }
        let press = photoSendMode == .pressToView
        let save = !press && allowOneTimePhotoSave
        let prepared = animated
            ? saveXauXatOneTimeAnimImage(image, allowSave: save, pressToView: press)
            : saveXauXatOneTimeImage(image, allowSave: save, pressToView: press)
        guard let prepared else { return nil }
        return (prepared.file, .xauXatImage(text: text, image: preview, privacy: prepared.privacy))
    }
}

// Filename selection checks for existing files. Serialize batches so two
// quick submissions cannot both claim the same filename before writing it.
private actor PhotoPreparation {
    static let shared = PhotoPreparation()

    // Work on an immutable snapshot, outside the main actor. Never submit the
    // caption alone or silently skip a photo if preparation fails.
    func prepare(_ draft: ComposeState, media: [(String, UploadContent?)], store: XauXatStorageScope) -> [ComposedMessage]? {
        var messages: [ComposedMessage] = []
        let quote: Int64? = if case let .quotedItem(item) = draft.contextItem { item.id } else { nil }
        for (index, entry) in media.enumerated() {
            let last = index == media.count - 1
            guard xauXatStorageScope() == store else { return nil }
            guard let (file, content) = draft.preparePhoto(entry, text: last ? draft.message : "") else {
                for msg in messages {
                    if let file = msg.fileSource { removeFile(file.filePath) }
                }
                return nil
            }
            messages.append(ComposedMessage(fileSource: file, quotedItemId: last ? quote : nil, msgContent: content))
        }
        return messages
    }
}

extension ChatModel {
    @MainActor
    func submitPhotos(_ draft: ComposeState, media: [(String, UploadContent?)], to destination: PhotoDestination, ttl: Int?, sign: Bool) {
        let token = UUID()
        let revision = draftRevision
        pendingPhotos[token] = destination
        Task { @MainActor [self] in
            defer { pendingPhotos[token] = nil }
            func currentChat() -> Chat? {
                guard pendingPhotos[token] == destination, currentUser?.userId == destination.userId,
                      xauXatStorageScope() == destination.store else { return nil }
                return getChat(destination.chatId)
            }
            func restore() {
                if draftRevision == revision, draftChatId == nil,
                   UserDefaults.standard.bool(forKey: DEFAULT_PRIVACY_SAVE_LAST_DRAFT) {
                    self.draft = draft
                    draftChatId = destination.chatId
                }
                rejectedPhoto.send((destination, draft))
            }

            guard currentChat() != nil else { return }
            let start = ProcessInfo.processInfo.systemUptime
            guard let messages = await PhotoPreparation.shared.prepare(draft, media: media, store: destination.store) else {
                guard currentChat() != nil else { return }
                restore()
                AlertManager.shared.showAlertMsg(title: "Could not prepare media", message: "Nothing was sent. Please try again.")
                return
            }
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            logger.info("Attachment prepared in \(elapsed, privacy: .public) ms")
            func discardPreparedFiles() {
                guard destination.store == xauXatStorageScope() else { return }
                for message in messages {
                    if let file = message.fileSource { removeFile(file.filePath) }
                }
            }
            guard let target = currentChat(), target.chatInfo.chatType == .direct, target.chatInfo.sendMsgEnabled else {
                discardPreparedFiles()
                if currentChat() != nil { restore() }
                return
            }
            let items = await apiSendMessages(type: .direct, id: target.chatInfo.apiId, scope: nil,
                                              ttl: ttl, sign: sign, composedMessages: messages)
            guard let items, !items.isEmpty else {
                discardPreparedFiles()
                if currentChat() != nil { restore() }
                return
            }
            guard let chat = currentChat() else { return }
            for item in items { addChatItem(chat.chatInfo, item) }
        }
    }
}

private func saveXauXatCodeLockedPhoto(
    _ image: UIImage,
    animated: Bool,
    code: String,
    maxAttempts: Int?,
    destroyAfterMaxAttempts: Bool,
    caption: String,
    allowSave: Bool
) async -> XauXatPreparedOneTimePhoto? {
    let imageData: Data?
    let fileName: String
    let mimeType: String
    if animated {
        imageData = image.imageData.flatMap(xauxatSanitizeAnimatedImageData)
        fileName = "photo.gif"
        mimeType = "image/gif"
    } else {
        let prepared = messageImageData(image)
        let hasAlpha = prepared?.hasAlpha == true
        imageData = prepared?.data
        fileName = hasAlpha ? "photo.png" : "photo.jpg"
        mimeType = hasAlpha ? "image/png" : "image/jpeg"
    }
    guard let imageData else { return nil }

    do {
        let envelopeData = try await Task.detached(priority: .userInitiated) {
            let payload = XauXatCodeLockedPayload(
                kind: .image,
                body: imageData,
                fileName: fileName,
                mimeType: mimeType,
                caption: caption.isEmpty ? nil : caption
            )
            return try XauXatCodeLockedEnvelope.seal(
                payload,
                code: code,
                maxAttempts: maxAttempts,
                destroyAfterMaxAttempts: destroyAfterMaxAttempts
            ).encoded()
        }.value
        return saveXauXatProtectedPhotoData(envelopeData, allowSave: allowSave)
    } catch {
        logger.error("Unable to protect XauXat photo: \(error.localizedDescription)")
        return nil
    }
}

private func saveXauXatCodeLockedAudio(
    recordingFileName: String,
    duration: Int,
    code: String,
    maxAttempts: Int?,
    destroyAfterMaxAttempts: Bool,
    caption: String
) async -> CryptoFile? {
    let source = getAppFilePath(recordingFileName)
    guard let audioData = try? Data(contentsOf: source) else { return nil }
    do {
        let envelopeData = try await Task.detached(priority: .userInitiated) {
            let payload = XauXatCodeLockedPayload(
                kind: .audio,
                body: audioData,
                fileName: "audio.m4a",
                mimeType: "audio/mp4",
                caption: caption.isEmpty ? nil : caption,
                duration: duration
            )
            return try XauXatCodeLockedEnvelope.seal(
                payload,
                code: code,
                maxAttempts: maxAttempts,
                destroyAfterMaxAttempts: destroyAfterMaxAttempts
            ).encoded()
        }.value
        let protectedFileName = generateNewFileName("audio", "xauxat")
        guard let protectedFile = saveFile(
            envelopeData,
            protectedFileName,
            encrypted: privacyEncryptLocalFilesGroupDefault.get()
        ) else { return nil }
        return protectedFile
    } catch {
        logger.error("Unable to protect XauXat audio: \(error.localizedDescription)")
        return nil
    }
}

private func saveXauXatCodeLockedVideo(
    url: URL,
    duration: Int,
    code: String,
    maxAttempts: Int?,
    destroyAfterMaxAttempts: Bool,
    caption: String
) async -> CryptoFile? {
    do {
        let envelopeData = try await Task.detached(priority: .userInitiated) {
            let videoData = try Data(contentsOf: url, options: [.mappedIfSafe, .uncached])
            let payload = XauXatCodeLockedPayload(
                kind: .video,
                body: videoData,
                fileName: "video.mp4",
                mimeType: "video/mp4",
                caption: caption.isEmpty ? nil : caption,
                duration: duration
            )
            return try XauXatCodeLockedEnvelope.seal(
                payload,
                code: code,
                maxAttempts: maxAttempts,
                destroyAfterMaxAttempts: destroyAfterMaxAttempts
            ).encoded()
        }.value
        let protectedFileName = generateNewFileName("video", "xauxat")
        guard let protectedFile = saveFile(
            envelopeData,
            protectedFileName,
            encrypted: privacyEncryptLocalFilesGroupDefault.get()
        ) else { return nil }
        removeFile(url)
        return protectedFile
    } catch {
        logger.error("Unable to protect XauXat video: \(error.localizedDescription)")
        return nil
    }
}

private func saveXauXatCodeLockedFile(
    url: URL,
    code: String,
    maxAttempts: Int?,
    destroyAfterMaxAttempts: Bool,
    caption: String
) async -> CryptoFile? {
    guard url.startAccessingSecurityScopedResource() else {
        logger.error("Unable to access selected file for XauXat protection")
        return nil
    }
    defer { url.stopAccessingSecurityScopedResource() }

    let originalFileName = url.lastPathComponent
    let mimeType = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
    do {
        let envelopeData = try await Task.detached(priority: .userInitiated) {
            let fileData = try Data(contentsOf: url, options: [.mappedIfSafe, .uncached])
            let payload = XauXatCodeLockedPayload(
                kind: .file,
                body: fileData,
                fileName: originalFileName,
                mimeType: mimeType,
                caption: caption.isEmpty ? nil : caption
            )
            return try XauXatCodeLockedEnvelope.seal(
                payload,
                code: code,
                maxAttempts: maxAttempts,
                destroyAfterMaxAttempts: destroyAfterMaxAttempts
            ).encoded()
        }.value
        let protectedFileName = generateNewFileName("document", "xauxat")
        return saveFile(
            envelopeData,
            protectedFileName,
            encrypted: privacyEncryptLocalFilesGroupDefault.get()
        )
    } catch {
        logger.error("Unable to protect XauXat file: \(error.localizedDescription)")
        return nil
    }
}

// Spec: spec/client/compose.md#ComposeView
struct ComposeView: View {
    @EnvironmentObject var chatModel: ChatModel
    @EnvironmentObject var theme: AppTheme
    @EnvironmentObject private var plusEntitlements: XauXatPlusEntitlements
    @ObservedObject var chat: Chat
    @ObservedObject var im: ItemsModel
    @Binding var composeState: ComposeState
    @Binding var showCommandsMenu: Bool
    @Binding var keyboardVisible: Bool
    @Binding var keyboardHiddenDate: Date
    @Binding var selectedRange: NSRange

    @State var linkUrl: String? = nil
    @State var hasSimplexLink: Bool = false
    @State var prevLinkUrl: String? = nil
    @State var pendingLinkUrl: String? = nil
    @State var cancelledLinks: Set<String> = []

    @Environment(\.colorScheme) private var colorScheme
    @State private var showChooseSource = false
    @State private var expressionLibrary: XauXatExpressionLibrary?
    @State private var showExpressions = false
    @State private var expressionKind: XauXatExpressionKind = .sticker
    @AppStorage("xauxatVoiceNoteMaskEnabled") private var voiceNoteMaskEnabled = false
    @AppStorage(XauXatVoiceMaskPreset.defaultPreferenceKey) private var voiceNotePreset = XauXatVoiceMaskPreset.veil
    @AppStorage("xauxatVoiceNoteAmbience") private var voiceNoteAmbience = XauXatCallAmbience.off
    @State private var showVoiceSettings = false
    @State private var voiceSendOnFinish = false
    @State private var expressionSending = false
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var showMediaPicker = false
    @State private var showTakePhoto = false
    @State var chosenMedia: [UploadContent] = []
    @State private var showFileImporter = false
    @State private var showCodeLockSetup = false
    @State private var showCodeLockPaywall = false
    @State private var codeLockCode: String?
    @State private var codeLockMaxAttempts: Int?
    @State private var codeLockDestroyOnExhaustion = false

    @State private var audioRecorder: AudioRecorder?
    @State private var voiceMessageRecordingTime: TimeInterval?
    @State private var voiceInteraction = VoiceRecordingInteraction()
    @State private var voiceRecordingLevels: [CGFloat] = []
    @State private var voiceRecordingViewVisible = false
    @State private var finishingVoiceFileName: String?
    @State private var voiceRecordingOwner = UUID()
    @Environment(\.scenePhase) private var scenePhase
    // for some reason voice message preview playback occasionally
    // fails to stop on ComposeVoiceView.playbackMode().onDisappear,
    // this is a workaround to fire an explicit event in certain cases
    @State private var stopPlayback: Bool = false

    @UserDefault(DEFAULT_PRIVACY_SAVE_LAST_DRAFT) private var saveLastDraft = true
    @UserDefault(DEFAULT_TOOLBAR_MATERIAL) private var toolbarMaterial = ToolbarMaterial.defaultMaterial
    @AppStorage(GROUP_DEFAULT_INCOGNITO, store: groupDefaults) private var incognitoDefault = false
    @AppStorage(GROUP_DEFAULT_PRIVACY_SANITIZE_LINKS, store: groupDefaults) private var privacySanitizeLinks = false
    @AppStorage(GROUP_DEFAULT_PRIVACY_LINK_PREVIEWS, store: groupDefaults) private var useLinkPreviews = true
    @AppStorage(GROUP_DEFAULT_PRIVACY_LINK_PREVIEWS_SHOW_ALERT, store: groupDefaults) private var linkPreviewsShowAlert = true
    @State private var pendingTextSend: UUID?
    @State private var updatingCompose = false
    @State private var textHandoff = ComposerTextHandoff()
    @State private var relayListExpanded = false
    @StateObject private var channelRelaysModel = ChannelRelaysModel.shared

    private var photoDestination: PhotoDestination? {
        guard chat.chatInfo.chatType == .direct, let owner = chatModel.currentUser?.userId else { return nil }
        return PhotoDestination(chatId: chat.id, userId: owner, store: xauXatStorageScope())
    }

    // Spec: spec/client/compose.md#body
    var body: some View {
        VStack(spacing: 0) {
            Divider()

            if pendingTextSend != nil || photoDestination.map({ chatModel.pendingPhotos.values.contains($0) }) == true {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    (pendingTextSend != nil ? Text("Connecting to Tor") : Text("Photo send pending")).font(.caption)
                    Spacer()
                }
                .foregroundColor(theme.colors.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }

            if chat.chatInfo.nextConnectPrepared,
               !composeState.inProgress,
               let user = chatModel.currentUser {
                ContextProfilePickerView(
                    chat: chat,
                    selectedUser: user
                )
                Divider()
            }

            let ownerState = ownerRelayState
            let subscriberState = subscriberRelayState
            if let gInfo = chat.chatInfo.groupInfo, gInfo.useRelays,
               ![.memRejected, .memLeft, .memRemoved, .memGroupDeleted].contains(gInfo.membership.memberStatus) {
                if gInfo.membership.memberRole == .owner {
                    if let s = ownerState, s.relays.isEmpty || s.activeCount < s.relays.count {
                        ownerChannelRelayBar(relays: s.relays, activeCount: s.activeCount, failedCount: s.failedCount, removedCount: s.removedCount)
                    }
                } else if let s = subscriberState {
                    let showProgress = !gInfo.nextConnectPrepared || composeState.inProgress
                    let resolvedCount = s.connectedCount + s.removedCount + s.failedCount
                    if s.total == 0 || s.removedCount + s.failedCount > 0 || resolvedCount < s.total {
                        subscriberChannelRelayBar(
                            hostnames: s.hostnames,
                            relayMembers: s.relayMembers,
                            connectedCount: s.connectedCount,
                            removedCount: s.removedCount,
                            failedCount: s.failedCount,
                            total: s.total,
                            showProgress: showProgress
                        )
                    }
                }
            }

            let userCantSendReason = chat.chatInfo.userCantSendReason(allRelaysBroken: (ownerState?.noActiveRelays ?? subscriberState?.noActiveRelays) ?? false)
            let composeEnabled = (
                userCantSendReason == nil ||
                (chat.chatInfo.groupInfo?.nextConnectPrepared ?? false) ||
                (chat.chatInfo.contact?.nextAcceptContactRequest ?? false)
            )
            Group {

                if let groupInfo = chat.chatInfo.groupInfo,
                   case let .groupChatScopeContext(groupScopeInfo) = im.secondaryIMFilter,
                   case let .memberSupport(member) = groupScopeInfo,
                   let member = member,
                   member.memberPending,
                   composeState.contextItem == .noContextItem,
                   composeState.noPreview {
                    ContextPendingMemberActionsView(
                        groupInfo: groupInfo,
                        member: member
                    )
                    Divider()
                }

                // preference checks should match checks in forwarding list
                let simplexLinkProhibited = im.secondaryIMFilter == nil && hasSimplexLink && !chat.groupFeatureEnabled(.simplexLinks)
                let fileProhibited = im.secondaryIMFilter == nil && composeState.attachmentPreview && !chat.groupFeatureEnabled(.files)
                let voiceProhibited = composeState.voicePreview && !chat.chatInfo.featureEnabled(.voice)
                let disableSendButton = !canSubmitMessage || simplexLinkProhibited || fileProhibited || voiceProhibited || expressionSending
                if simplexLinkProhibited {
            msgNotAllowedView("Connection links not allowed", icon: "link")
                    Divider()
                } else if fileProhibited {
                    msgNotAllowedView("Files and media not allowed", icon: "doc")
                    Divider()
                } else if voiceProhibited {
                    msgNotAllowedView("Voice messages not allowed", icon: "mic")
                    Divider()
                }
                if codeLockCode != nil {
                    codeLockStatusView()
                    Divider()
                }
                contextItemView()
                switch (composeState.editing, composeState.preview) {
                case (true, .filePreview): EmptyView()
                case (true, .voicePreview): EmptyView() // ? we may allow playback when editing is allowed
                default: previewView()
                }

                let contact = chat.chatInfo.contact

                if chat.chatInfo.groupInfo?.nextConnectPrepared == true {
                    if chat.chatInfo.groupInfo?.businessChat == nil {
                        let isChannel = chat.chatInfo.groupInfo?.useRelays == true
                        connectButtonView(
                            isChannel ? "Join channel" : "Join group",
                            icon: isChannel ? "antenna.radiowaves.left.and.right.circle.fill" : "person.2.fill",
                            connect: connectPreparedGroup
                        )
                    } else {
                        sendContactRequestView(disableSendButton, icon: "briefcase.fill", sendRequest: connectPreparedGroup)
                    }
                } else if contact?.nextSendGrpInv == true {
                    contextSendMessageToConnect("Send direct message to connect")
                    Divider()
                    HStack (alignment: .center) {
                        attachmentAndCommandsButtons().disabled(true)
                        sendMessageView(disableSendButton, sendToConnect: sendMemberContactInvitation)
                    }
                    .padding(.horizontal, 12)
                } else if let contact,
                          contact.nextConnectPrepared == true,
                          let linkType = contact.preparedContact?.uiConnLinkType {
                    switch linkType {
                    case .inv:
                        connectButtonView("Connect", icon: "person.fill.badge.plus", connect: sendConnectPreparedContact)
                    case .con:
                        if contact.isBot {
                            connectButtonView("Connect", icon: "bolt.fill", connect: sendConnectPreparedContact)
                        } else {
                            sendContactRequestView(disableSendButton, icon: "person.fill.badge.plus", sendRequest: sendConnectPreparedContactRequest)
                        }
                    }
                } else if contact?.nextAcceptContactRequest == true, let crId = contact?.contactRequestId {
                    ContextContactRequestActionsView(contactRequestId: crId)
                } else if let ct = contact, ct.nextAcceptContactRequest, let groupDirectInv = ct.groupDirectInv {
                    ContextMemberContactActionsView(contact: ct, groupDirectInv: groupDirectInv)
                } else if !voiceRecordingPaused {
                    HStack (alignment: .center) {
                        attachmentAndCommandsButtons(showVoiceMask: true)
                            .disabled(!canSubmitMessage)
                        sendMessageView(
                            disableSendButton,
                            placeholder: chat.chatInfo.groupInfo.map { gi in
                                gi.useRelays && gi.membership.memberRole >= .owner && chat.chatInfo.groupChatScope() == nil
                                ? NSLocalizedString("Broadcast", comment: "compose placeholder for channel owner")
                                : nil
                            } ?? nil
                        )
                    }
                    .padding(.horizontal, 12)
                }

            } // Group
            .disabled(!composeEnabled)
            .if(!composeEnabled) { v in
                v.onTapGesture {
                    if let reason = userCantSendReason {
                        AlertManager.shared.showAlertMsg(
                            title: "You can't send messages!",
                            message: reason.alertMessage
                        )
                    }
                }
            }
            if showExpressions, let library = expressionLibrary {
                let userID = chatModel.currentUser?.userId
                let scope = xauXatStorageScope()
                Divider()
                XauXatExpressionsView(
                    library: library,
                    kind: $expressionKind,
                    allowStickers: expressionsAllowStickers,
                    allowSounds: expressionsAllowSounds,
                    allowPlayback: chatModel.activeCall == nil && !voiceInteraction.active,
                    sending: expressionSending || composeState.inProgress,
                    close: closeExpressions,
                    select: stageExpression,
                    canSaveSticker: {
                        expressionLibrary === library && userID == chatModel.currentUser?.userId
                            && scope == xauXatStorageScope()
                            && UIApplication.shared.applicationState == .active
                            && (!UserDefaults.standard.bool(forKey: DEFAULT_PERFORM_LA)
                                || chatModel.contentViewAccessAuthenticated)
                    }
                )
                .frame(height: verticalSizeClass == .compact ? 230 : 320)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .background {
            Color.clear
                .overlay(ToolbarMaterial.material(toolbarMaterial))
                .ignoresSafeArea(.all, edges: .bottom)
        }
        .onReceive(chatModel.rejectedPhoto) { rejection in
            let (destination, draft) = rejection
            guard destination == photoDestination, chatModel.chatId == chat.id,
                  composeState.canRestorePhoto, chosenMedia.isEmpty, codeLockCode == nil,
                  !voiceInteraction.active, !expressionSending else { return }
            composeState = draft
        }
        .onChange(of: composeState.message) { msg in
            pendingTextSend = nil
            if updatingCompose {
                updatingCompose = false
                return
            }
            var parsedMsg = parseSimpleXMarkdown(msg)
            if privacySanitizeLinks, let parsed = parsedMsg {
                let r = sanitizeMessage(parsed)
                if let sanitizedPos = r.sanitizedPos {
                    updatingCompose = true
                    composeState = composeState.copy(message: r.message, parsedMessage: r.parsedMsg)
                    if sanitizedPos < selectedRange.location {
                        selectedRange = NSRange(location: sanitizedPos, length: 0)
                    }
                    parsedMsg = r.parsedMsg
                } else {
                    composeState = composeState.copy(parsedMessage: parsedMsg)
                }
            } else {
                composeState = composeState.copy(parsedMessage: parsedMsg ?? FormattedText.plain(msg))
            }
            if codeLockCode == nil && composeState.linkPreviewAllowed && useLinkPreviews {
                if !msg.isEmpty {
                    showLinkPreview(parsedMsg)
                } else {
                    resetLinkPreview()
                    hasSimplexLink = false
                    composeState = composeState.copy(preview: .noPreview)
                }
            } else {
                resetLinkPreview()
                hasSimplexLink = !msg.isEmpty && !chat.groupFeatureEnabled(.simplexLinks) && getMessageLinks(parsedMsg).hasSimplexLink
                if composeState.linkPreviewAllowed {
                    composeState = composeState.copy(preview: .noPreview)
                }
            }
        }
        .onChange(of: chat.chatInfo.sendMsgEnabled) { sendEnabled in
            if !sendEnabled {
                closeExpressions()
                cancelCurrentVoiceRecording()
                clearCurrentDraft()
                clearState()
            }
        }
        .onChange(of: chatModel.draftChatId) { draftId in
            // A message sent from an earlier visit to this chat came back.
            if draftId == draftChatId(chat.id, chat.chatInfo.groupChatScope()), composeState.empty,
               codeLockCode == nil, let draft = chatModel.draft {
                composeState = draft
            }
        }
        .onChange(of: composeState.inProgress) { inProgress in
            if inProgress {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    composeState.progressByTimeout = composeState.inProgress
                }
            } else {
                composeState.progressByTimeout = false
            }
        }
        .onChange(of: composeState.contextItem) { contextItem in
            pendingTextSend = nil
            if composeState.attachmentDisabled { closeExpressions() }
            if contextItem != .noContextItem {
                codeLockCode = nil
                codeLockMaxAttempts = nil
                codeLockDestroyOnExhaustion = false
            }
        }
        .confirmationDialog("Attach", isPresented: $showChooseSource, titleVisibility: .visible) {
            if canConfigureCodeLockedText {
                Button("Protect content with code", action: configureCodeLock)
            }
            Button("Stickers & sounds") {
                openExpressions()
            }
            Button("Take picture") {
                showTakePhoto = true
            }
            Button("Choose from library") {
                showMediaPicker = true
            }
            if UIPasteboard.general.hasImages {
                Button("Paste image") {
                    UIPasteboard.general.itemProviders.forEach { p in
                        if p.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
                            p.loadFileRepresentation(forTypeIdentifier: UTType.data.identifier) { url, error in
                                if let url = url, let image = UploadContent.loadFromURL(url: url, forMessage: true) {
                                    chosenMedia.append(image)
                                }
                            }
                        }
                    }
                }
            }
            Button("Choose file") {
                showFileImporter = true
            }
        }
        .fullScreenCover(isPresented: $showTakePhoto) {
            ZStack {
                Color.black.edgesIgnoringSafeArea(.all)
                CameraImageListPicker(images: $chosenMedia)
            }
        }
        .sheet(isPresented: $showMediaPicker) {
            LibraryMediaListPicker(addMedia: addMediaContent, selectionLimit: 10, forMessage: true, finishedPreprocessing: finishedPreprocessingMediaContent) { itemsSelected in
                await MainActor.run {
                    showMediaPicker = false
                    if itemsSelected {
                        composeState = composeState.copy(preview: .mediaPreviews(mediaPreviews: []))
                    }
                }
            }
        }
        .onChange(of: chatModel.currentUser?.userId) { _ in
            pendingTextSend = nil
            closeExpressions()
        }
        .onChange(of: keyboardVisible) { visible in
            if visible { closeExpressions() }
        }
        .sheet(isPresented: $showCodeLockSetup) {
            XauXatCodeLockSetupView { code, maxAttempts, destroyOnExhaustion in
                codeLockCode = code
                codeLockMaxAttempts = maxAttempts
                codeLockDestroyOnExhaustion = destroyOnExhaustion
                if case .linkPreview = composeState.preview {
                    resetLinkPreview()
                    composeState = composeState.copy(preview: .noPreview)
                }
            }
        }
        .sheet(isPresented: $showCodeLockPaywall) {
            NavigationView {
                XauXatPlusView()
                    .navigationTitle("XauXat Plus")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showCodeLockPaywall = false }
                        }
                    }
            }
        }
        .onChange(of: chosenMedia) { selected in
            // Clear/cancel already updates the preview. A delayed empty selection
            // must not erase a restored photo or the next draft.
            guard !selected.isEmpty else { return }
            Task { @MainActor in
                var media: [(String, UploadContent)] = []
                for content in selected {
                    if let img = await resizeImageToStrSize(content.uiImage, maxDataSize: 14000) {
                        media.append((img, content))
                    }
                }
                guard chosenMedia == selected else { return }
                composeState = composeState.copy(preview: media.isEmpty ? .noPreview : .mediaPreviews(mediaPreviews: media))
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.data],
            allowsMultipleSelection: false
        ) { result in
            if case let .success(files) = result, let fileURL = files.first {
                do {
                    var fileSize: Int? = nil
                    if fileURL.startAccessingSecurityScopedResource() {
                        let resourceValues = try fileURL.resourceValues(forKeys: [.fileSizeKey])
                        fileSize = resourceValues.fileSize
                    }
                    fileURL.stopAccessingSecurityScopedResource()
                    if let fileSize = fileSize,
                        fileSize <= maxFileSize {
                        composeState = composeState.copy(preview: .filePreview(fileName: fileURL.lastPathComponent, file: fileURL))
                    } else {
                        let prettyMaxFileSize = ByteCountFormatter.string(fromByteCount: maxFileSize, countStyle: .binary)
                        AlertManager.shared.showAlertMsg(
                            title: "Large file!",
                            message: "Currently maximum supported file size is \(prettyMaxFileSize)."
                        )
                    }
                } catch {
                    logger.error("ComposeView fileImporter error \(error.localizedDescription)")
                }
            }
        }
        .onDisappear {
            textHandoff.leftText = codeLockCode == nil ? composeState.message : nil
            pendingTextSend = nil
            voiceRecordingViewVisible = false
            if voiceInteraction.active && !voiceInteraction.ready && voiceInteraction.phase != .finishing {
                cancelCurrentVoiceRecording()
            }
            closeExpressions()
            if codeLockCode != nil {
                cancelCurrentVoiceRecording()
                clearCurrentDraft()
            } else if composeState.liveMessage != nil
                && (!composeState.message.isEmpty || composeState.liveMessage?.sentMsg != nil) {
                cancelCurrentVoiceRecording()
                clearCurrentDraft()
                sendMessage(ttl: nil)
                resetLinkPreview()
            } else if (composeState.inProgress) {
                clearCurrentDraft()
            } else if !composeState.empty  {
                if case .recording = composeState.voiceMessageRecordingState {
                    finishVoiceMessageRecording()
                    if let fileName = composeState.voiceMessageRecordingFileName {
                        chatModel.filesToDelete.insert(getAppFilePath(fileName))
                    }
                }
                if saveLastDraft {
                    saveCurrentDraft()
                }
            } else {
                cancelCurrentVoiceRecording()
                clearCurrentDraft()
                clearState()
            }
            if finishingVoiceFileName == nil {
                audioRecorder?.stop()
                audioRecorder = nil
            }
            chatModel.removeLiveDummy(animated: false)
            codeLockCode = nil
            codeLockMaxAttempts = nil
            codeLockDestroyOnExhaustion = false
        }
        .onChange(of: chatModel.stopPreviousRecPlay) { source in
            if composeState.voiceMessageRecordingState == .recording,
               source != composeState.voiceMessageRecordingFileName.map(getAppFilePath) {
                finishVoiceMessageRecording()
            }
        }
        .onChange(of: chat.chatInfo.featureEnabled(.voice)) { vmAllowed in
            if !vmAllowed {
                cancelCurrentVoiceRecording()
                if composeState.voicePreview { clearState() }
            }
        }
        .onChange(of: chatModel.chatId) { _ in pendingTextSend = nil }
        .onChange(of: scenePhase) { phase in
            if phase != .active { pendingTextSend = nil }
            if phase == .background {
                if voiceInteraction.active && !voiceInteraction.ready && voiceInteraction.phase != .finishing {
                    cancelCurrentVoiceRecording()
                } else if composeState.voiceMessageRecordingState == .recording {
                    finishVoiceMessageRecording()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notification in
            if let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
               type == AVAudioSession.InterruptionType.began.rawValue {
                if voiceInteraction.active && !voiceInteraction.ready && voiceInteraction.phase != .finishing {
                    cancelCurrentVoiceRecording()
                } else if composeState.voiceMessageRecordingState == .recording {
                    finishVoiceMessageRecording()
                }
            }
        }
        .onAppear {
            textHandoff.leftText = nil
            voiceRecordingViewVisible = true
            if case let .voicePreview(fileName, duration) = composeState.preview {
                voiceMessageRecordingTime = TimeInterval(duration)
                if composeState.voiceMessageRecordingState == .recording {
                    if let pending = AudioRecorder.pending(fileName) {
                        bindVoiceRecorder(pending)
                        audioRecorder = pending
                        voiceMessageRecordingTime = pending.duration
                        finishVoiceMessageRecording()
                    } else {
                        updateComposeVMRFinished()
                    }
                }
            }
        }
        .sheet(isPresented: $showVoiceSettings) { voiceNoteSettings }
    }

    private var ownerRelayState: (relays: [GroupRelay], activeCount: Int, failedCount: Int, removedCount: Int, noActiveRelays: Bool)? {
        guard let gInfo = chat.chatInfo.groupInfo, gInfo.useRelays,
              gInfo.membership.memberRole == .owner,
              ![.memLeft, .memRemoved, .memGroupDeleted].contains(gInfo.membership.memberStatus)
        else { return nil }
        guard channelRelaysModel.groupId == gInfo.groupId else { return nil }
        let relays = channelRelaysModel.groupRelays
        guard !relays.isEmpty else { return ([], 0, 0, 0, true) }
        let relayMembers = relays.map { relay in
            (relay, chatModel.groupMembers.first(where: { $0.wrapped.groupMemberId == relay.groupMemberId })?.wrapped)
        }
        let removedCount = relayMembers.filter { (_, m) in relayMemberRemoved(m?.memberStatus) }.count
        let activeCount = relayMembers.filter { (relay, m) in !relayMemberRemoved(m?.memberStatus) && relay.relayStatus == .active && m?.activeConn?.connFailedErr == nil }.count
        let failedCount = relayMembers.filter { (_, m) in !relayMemberRemoved(m?.memberStatus) && m?.activeConn?.connFailedErr != nil }.count
        let noActiveRelays = activeCount == 0 && (failedCount + removedCount) == relays.count
        return (relays, activeCount, failedCount, removedCount, noActiveRelays)
    }

    private var subscriberRelayState: (hostnames: [String], relayMembers: [GMember], connectedCount: Int, removedCount: Int, failedCount: Int, total: Int, noActiveRelays: Bool)? {
        guard let gInfo = chat.chatInfo.groupInfo, gInfo.useRelays,
              gInfo.membership.memberRole != .owner,
              ![.memRejected, .memLeft, .memRemoved, .memGroupDeleted].contains(gInfo.membership.memberStatus)
        else { return nil }
        let hostnames = (chatModel.channelRelayHostnames[gInfo.groupId] ?? []).sorted()
        let relayMembers = chatModel.groupMembers
            .filter { $0.wrapped.memberRole == .relay && ![.memRemoved, .memGroupDeleted].contains($0.wrapped.memberStatus) }
            .sorted { hostFromRelayLink($0.wrapped.relayLink ?? "") < hostFromRelayLink($1.wrapped.relayLink ?? "") }
        let removedCount = relayMembers.filter { relayMemberRemoved($0.wrapped.memberStatus) }.count
        let connectedCount = relayMembers.filter { !relayMemberRemoved($0.wrapped.memberStatus) && $0.wrapped.activeConn?.connStatus == .ready && $0.wrapped.activeConn?.connFailedErr == nil }.count
        let failedCount = relayMembers.filter { !relayMemberRemoved($0.wrapped.memberStatus) && $0.wrapped.activeConn?.connFailedErr != nil }.count
        let total = relayMembers.count > 0 ? relayMembers.count : hostnames.count
        let noActiveRelays = connectedCount == 0 && (removedCount + failedCount) == total
        return (hostnames, relayMembers, connectedCount, removedCount, failedCount, total, noActiveRelays)
    }

    private var disabledText: LocalizedStringKey? {
        chat.chatInfo.userCantSendReason(allRelaysBroken: (ownerRelayState?.noActiveRelays ?? subscriberRelayState?.noActiveRelays) ?? false)?.composeLabel
    }

    @ViewBuilder private func ownerChannelRelayBar(relays: [GroupRelay], activeCount: Int, failedCount: Int, removedCount: Int) -> some View {
        let total = relays.count
        let allBroken = activeCount == 0 && (failedCount + removedCount) == total
        let sorted = relays.map { relay in
            (relay, chatModel.groupMembers.first(where: { $0.wrapped.groupMemberId == relay.groupMemberId })?.wrapped)
        }.sorted { relayDisplayName($0.0) < relayDisplayName($1.0) }
        VStack(spacing: 0) {
            relayBarHeader {
                if !allBroken && activeCount + failedCount + removedCount < total {
                    RelayProgressIndicator(active: activeCount, total: total)
                }
                if total == 0 {
                    Text("No relays")
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundColor(.orange)
                } else if allBroken {
                    if removedCount == total {
                        Text("All relays removed")
                    } else if failedCount == total {
                        Text("All relays failed")
                    } else {
                        Text("No active relays")
                    }
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundColor(.orange)
                } else if activeCount + failedCount + removedCount >= total {
                    if failedCount > 0 && removedCount > 0 {
                        Text(String.localizedStringWithFormat(NSLocalizedString("%d relays not active", comment: "channel relay bar"), failedCount + removedCount))
                    } else if failedCount > 0 {
                        Text(String.localizedStringWithFormat(NSLocalizedString("%d relays failed", comment: "channel relay bar"), failedCount))
                    } else {
                        Text(String.localizedStringWithFormat(NSLocalizedString("%d relays removed", comment: "channel relay bar"), removedCount))
                    }
                } else if failedCount > 0 && removedCount > 0 {
                    Text(String.localizedStringWithFormat(NSLocalizedString("%d/%d relays active, %d errors", comment: "channel relay bar"), activeCount, total, failedCount + removedCount))
                } else if failedCount > 0 {
                    Text(String.localizedStringWithFormat(NSLocalizedString("%d/%d relays active, %d failed", comment: "channel relay bar"), activeCount, total, failedCount))
                } else if removedCount > 0 {
                    Text(String.localizedStringWithFormat(NSLocalizedString("%d/%d relays active, %d removed", comment: "channel relay bar"), activeCount, total, removedCount))
                } else {
                    Text(String.localizedStringWithFormat(NSLocalizedString("%d/%d relays active", comment: "channel relay bar progress"), activeCount, total))
                }
            }
            if relayListExpanded {
                if allBroken {
                    Text("Add relays to restore message delivery.")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .font(.caption)
                        .foregroundColor(theme.colors.secondary)
                        .padding(.leading, 12)
                        .padding(.trailing)
                        .padding(.bottom, 4)
                }
                ForEach(sorted, id: \.0.id) { (relay, m) in
                    if let err = m?.activeConn?.connFailedErr {
                        Button {
                            showAlert(
                                NSLocalizedString("Relay connection failed", comment: "alert title"),
                                message: err
                            )
                        } label: {
                            ownerRelayDetailRow(relay, connFailed: true, memberStatus: m?.memberStatus)
                        }
                        .buttonStyle(.plain)
                    } else {
                        ownerRelayDetailRow(relay, connFailed: false, memberStatus: m?.memberStatus)
                    }
                }
            }
        }
        .padding(.bottom, relayListExpanded ? 4 : 0)
        .animation(nil, value: relayListExpanded)
    }

    private func ownerRelayDetailRow(_ relay: GroupRelay, connFailed: Bool, memberStatus: GroupMemberStatus?) -> some View {
        relayBarDetailRow {
            Text(relayDisplayName(relay)).foregroundColor(theme.colors.secondary)
            Spacer()
            relayStatusIndicator(relay.relayStatus, connFailed: connFailed, memberStatus: memberStatus)
        }
    }

    @ViewBuilder private func subscriberChannelRelayBar(
        hostnames: [String],
        relayMembers: [GMember],
        connectedCount: Int,
        removedCount: Int,
        failedCount: Int,
        total: Int,
        showProgress: Bool
    ) -> some View {
        let errorCount = removedCount + failedCount
        let allBroken = connectedCount == 0 && errorCount == total
        VStack(spacing: 0) {
            relayBarHeader {
                if total == 0 {
                    Text("No relays")
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundColor(.orange)
                } else if allBroken {
                    if removedCount == total {
                        Text("All relays removed")
                    } else if failedCount == total {
                        Text("All relays failed")
                    } else {
                        Text("No active relays")
                    }
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundColor(.orange)
                } else {
                    if showProgress && connectedCount + errorCount < total {
                        RelayProgressIndicator(active: connectedCount, total: total)
                    }
                    if connectedCount + removedCount + failedCount >= total, removedCount + failedCount > 0 {
                        if failedCount > 0 && removedCount > 0 {
                            Text(String.localizedStringWithFormat(NSLocalizedString("%d relays not active", comment: "channel subscriber relay bar"), failedCount + removedCount))
                        } else if failedCount > 0 {
                            Text(String.localizedStringWithFormat(NSLocalizedString("%d relays failed", comment: "channel subscriber relay bar"), failedCount))
                        } else if removedCount > 0 {
                            Text(String.localizedStringWithFormat(NSLocalizedString("%d relays removed", comment: "channel subscriber relay bar"), removedCount))
                        }
                    } else if failedCount > 0 && removedCount > 0 {
                        Text(String.localizedStringWithFormat(NSLocalizedString("%d/%d relays connected, %d errors", comment: "channel subscriber relay bar"), connectedCount, total, errorCount))
                    } else if failedCount > 0 {
                        Text(String.localizedStringWithFormat(NSLocalizedString("%d/%d relays connected, %d failed", comment: "channel subscriber relay bar"), connectedCount, total, failedCount))
                    } else if removedCount > 0 {
                        Text(String.localizedStringWithFormat(NSLocalizedString("%d/%d relays connected, %d removed", comment: "channel subscriber relay bar"), connectedCount, total, removedCount))
                    } else {
                        Text(String.localizedStringWithFormat(NSLocalizedString("%d/%d relays connected", comment: "channel subscriber relay bar progress"), connectedCount, total))
                    }
                }
            }
            if relayListExpanded {
                if allBroken {
                    Text("Waiting for channel owner to add relays.")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .font(.caption)
                        .foregroundColor(theme.colors.secondary)
                        .padding(.leading, 12)
                        .padding(.trailing)
                        .padding(.bottom, 4)
                }
                if relayMembers.isEmpty {
                    ForEach(hostnames, id: \.self) { relay in
                        relayBarDetailRow {
                            Text(String.localizedStringWithFormat(NSLocalizedString("via %@", comment: "relay hostname"), hostFromRelayLink(relay)))
                                .foregroundColor(theme.colors.secondary)
                            Spacer()
                        }
                    }
                } else {
                    ForEach(relayMembers) { member in
                        let m = member.wrapped
                        let host = m.relayLink.map { hostFromRelayLink($0) }
                        let failedErr = m.activeConn?.connFailedErr
                        if let err = failedErr {
                            Button {
                                showAlert(
                                    NSLocalizedString("Relay connection failed", comment: "alert title"),
                                    message: err
                                )
                            } label: {
                                subscriberRelayDetailRow(m, host: host, connFailed: true)
                            }
                            .buttonStyle(.plain)
                        } else {
                            subscriberRelayDetailRow(m, host: host, connFailed: false)
                        }
                    }
                }
            }
        }
        .padding(.bottom, relayListExpanded ? 4 : 0)
        .animation(nil, value: relayListExpanded)
    }

    private func subscriberRelayDetailRow(_ m: GroupMember, host: String?, connFailed: Bool) -> some View {
        relayBarDetailRow {
            Text(String.localizedStringWithFormat(NSLocalizedString("via %@", comment: "relay hostname"), host ?? m.chatViewName))
                .foregroundColor(theme.colors.secondary)
            Spacer()
            let status = relayConnStatus(m)
            Circle()
                .fill(status.color)
                .frame(width: 8, height: 8)
            Text(status.text)
                .foregroundColor(theme.colors.secondary)
            if connFailed {
                Image(systemName: "exclamationmark.circle")
                    .foregroundColor(.accentColor)
            }
        }
    }

    private func relayBarHeader<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        Button {
            withAnimation(nil) { relayListExpanded.toggle() }
        } label: {
            HStack(spacing: 8) {
                content()
                Spacer()
                Image(systemName: relayListExpanded ? "chevron.down" : "chevron.up")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(theme.colors.secondary)
                    .opacity(0.7)
            }
            .font(.callout)
            .foregroundColor(theme.colors.secondary)
            .padding(.top, 8)
            .padding(.bottom, relayListExpanded ? 4 : 8)
            .padding(.leading, 12)
            .padding(.trailing)
        }
    }

    private func relayBarDetailRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack {
            content()
        }
        .font(.caption)
        .padding(.leading, 12)
        .padding(.trailing)
        .padding(.vertical, 2)
    }


    private func relayMemberRemoved(_ status: GroupMemberStatus?) -> Bool {
        status.map { [.memLeft, .memRemoved, .memGroupDeleted].contains($0) } ?? false
    }

    private func connectButtonView(_ label: LocalizedStringKey, icon: String, connect: @escaping () -> Void) -> some View {
        Button(action: connect) {
            ZStack(alignment: .trailing) {
                Label(label, systemImage: icon)
                    .frame(maxWidth: .infinity)
                if composeState.progressByTimeout && chat.chatInfo.groupInfo?.useRelays != true {
                    ProgressView()
                        .padding()
                }
            }
        }
        .frame(height: 57)
        .disabled(composeState.inProgress)
    }

    private func sendContactRequestView(_ disableSendButton: Bool, icon: String, sendRequest: @escaping () -> Void) -> some View {
        HStack (alignment: .center) {
            sendMessageView(
                disableSendButton,
                placeholder: NSLocalizedString("Add message", comment: "placeholder for sending contact request"),
                sendToConnect: sendRequest
            )
            if composeState.whitespaceOnly {
                Button(action: sendRequest) {
                    HStack {
                        Text("Connect").fontWeight(.medium)
                        Image(systemName: icon)
                    }
                }
                .padding(.horizontal, 8)
                .disabled(composeState.inProgress)
            }
        }
        .padding(.horizontal, 12)
    }

    // Keep the text editor mounted during startup. The user can draft now
    // and explicitly submit after messaging starts. Vault writes stay local.
    private var canSubmitMessage: Bool {
        chat.chatInfo.chatType == .local ? chatModel.localChatReady : chatModel.chatRunning == true
    }

    // Spec: spec/client/compose.md#sendMessageView
    private func sendMessageView(_ disableSendButton: Bool, placeholder: String? = nil, sendToConnect: (() -> Void)? = nil) -> some View {
        ZStack(alignment: .leading) {
            SendMessageView(
                placeholder: disabledText != nil ? nil : placeholder,
                composeState: $composeState,
                selectedRange: $selectedRange,
                sendMessage: { ttl in
                    sendMessage(ttl: ttl)
                    resetLinkPreview()
                },
                sendSignedMessage: {
                    sendMessage(ttl: nil, sign: true)
                    resetLinkPreview()
                },
                sendLiveMessage: canSubmitMessage && chat.chatInfo.chatType != .local && codeLockCode == nil ? sendLiveMessage : nil,
                updateLiveMessage: updateLiveMessage,
                cancelLiveMessage: {
                    composeState.liveMessage = nil
                    chatModel.removeLiveDummy()
                },
                sendToConnect: sendToConnect,
                hideSendButton: chat.chatInfo.nextConnect && chat.chatInfo.contact?.nextSendGrpInv != true && composeState.whitespaceOnly,
                showVoiceMessageButton: canSubmitMessage,
                voiceMessageAllowed: codeLockCode == nil && chat.chatInfo.featureEnabled(.voice),
                disableSendButton: disableSendButton || pendingTextSend != nil,
                showEnableVoiceMessagesAlert: chat.chatInfo.showEnableVoiceMessagesAlert,
                voiceInteraction: voiceInteraction,
                voiceRecordingTime: voiceMessageRecordingTime ?? 0,
                voiceRecordingLevels: voiceRecordingLevels,
                startVoiceMessageRecording: beginVoiceMessageRecording,
                moveVoiceMessageRecording: moveVoiceMessageRecording,
                releaseVoiceMessageRecording: releaseVoiceMessageRecording,
                cancelVoiceMessageTouch: cancelVoiceMessageTouch,
                discardVoiceMessageRecording: discardVoiceMessageRecording,
                finishVoiceMessageRecording: finishVoiceMessageRecording,
                allowVoiceMessagesToContact: allowVoiceMessagesToContact,
                timedMessageAllowed: chat.chatInfo.featureEnabled(.timedMessages),
                showSign: chat.chatInfo.groupInfo?.useRelays == true,
                onMediaAdded: { media in if !media.isEmpty { chosenMedia = media }},
                keyboardVisible: $keyboardVisible,
                keyboardHiddenDate: $keyboardHiddenDate,
                composerIconColor: composerIconColor,
                editorAccessories: sendToConnect == nil ? AnyView(expressionButtons) : nil,
                voiceAccessories: sendToConnect == nil ? AnyView(cameraComposerButton) : nil,
                listenOnce: canSetVoiceListenOnce ? $composeState.voiceListenOnce : nil,
                sendVoiceRecording: {
                    voiceSendOnFinish = true
                    finishVoiceMessageRecording()
                },
                sendButtonColor: composerIconColor,
                textHandoff: textHandoff
            )
            .disabled(!chat.chatInfo.sendMsgEnabled || expressionSending)

            if let disabledText {
                Text(disabledText)
                    .italic()
                    .foregroundColor(theme.colors.secondary)
                    .padding(.horizontal, 12)
            }
        }
    }

    @ViewBuilder private func attachmentAndCommandsButtons(showVoiceMask: Bool = false) -> some View {
        let msg = composeState.message.trimmingCharacters(in: .whitespaces)
        let showAttachment = chat.chatInfo.contact?.profile.peerType != .bot || chat.chatInfo.featureEnabled(.files)
        let showCommands = chat.chatInfo.useCommands && (!showAttachment || msg.isEmpty || msg.starts(with: "/"))
        if showCommands {
            commandsButton()
        }
        if showAttachment {
            attachmentButton()
                .padding(.trailing, 3)
                .disabled(voiceInteraction.active || composeState.voicePreview)
                .if(showCommands) { v in v.padding(.leading, 3) }
        }
        if showVoiceMask && showsVoiceMaskButton {
            voiceMaskComposerButton
        }
        if canConfigureCodeLockedText && (codeLockCode != nil || !showAttachment) {
            codeLockButton()
                .padding(.leading, 3)
        }
    }

    @ViewBuilder private var expressionButtons: some View {
        HStack(spacing: 0) {
            if expressionsAllowSounds {
                expressionButton(.sound, icon: "waveform", label: "Audio stickers")
            }
            if expressionsAllowStickers {
                expressionButton(.sticker, icon: "face.smiling", label: "Stickers")
            }
        }
        .disabled(expressionSending || composeState.attachmentDisabled || codeLockCode != nil || !chat.chatInfo.sendMsgEnabled)
    }

    private func expressionButton(_ kind: XauXatExpressionKind, icon: String, label: LocalizedStringKey) -> some View {
        Button {
            if showExpressions && expressionKind == kind {
                closeExpressions()
            } else {
                openExpressions(kind)
            }
        } label: {
            Image(systemName: icon).font(.body).frame(width: 36, height: 44)
        }
        .accessibilityLabel(Text(label))
        .accessibilityAddTraits(showExpressions && expressionKind == kind ? .isSelected : [])
        .foregroundColor(composerIconColor)
    }

    private var showsVoiceMaskButton: Bool {
        chat.chatInfo.featureEnabled(.voice) && codeLockCode == nil && !voiceInteraction.active
            && composeState.noPreview && composeState.message.isEmpty && !composeState.editing
            && !composeState.forwarding && composeState.liveMessage == nil && !chat.chatInfo.nextConnect
    }

    private var voiceMaskComposerButton: some View {
        Button { showVoiceSettings = true } label: {
            Image("xauxat-mask")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 24, height: 24)
                .frame(width: 38, height: 44)
        }
        .disabled(composeState.attachmentDisabled || !chat.chatInfo.sendMsgEnabled || expressionSending)
        .foregroundColor(voiceNoteMaskEnabled ? composerIconColor : theme.colors.secondary.opacity(0.8))
        .accessibilityLabel("Voice effects")
        .accessibilityValue(voiceNoteMaskEnabled ? "Voice Mask on" : "Voice Mask off")
    }

    @ViewBuilder private var cameraComposerButton: some View {
        if UIImagePickerController.isSourceTypeAvailable(.camera) && expressionsAllowStickers && codeLockCode == nil {
            Button { showTakePhoto = true } label: {
                Image(systemName: "camera").font(.title3).frame(width: 40, height: 44)
            }
            .disabled(composeState.attachmentDisabled)
            .foregroundColor(composerIconColor)
            .accessibilityLabel("Camera")
        }
    }

    private var canSetVoiceListenOnce: Bool {
        codeLockCode == nil && chat.chatInfo.chatType != .local && !composeState.editing
            && (voiceInteraction.active || composeState.voiceMaskingState != .unavailable)
    }

    /// The mask as tall as the letters beside it. A menu shows images at their own
    /// size and its closed row leaves no gap before the name, so the image has both.
    private var voiceMaskGlyph: UIImage? {
        guard let mask = UIImage(named: "xauxat-mask"), mask.size.height > 0 else { return nil }
        let height = UIFont.preferredFont(forTextStyle: .body).capHeight
        let size = CGSize(width: height * mask.size.width / mask.size.height, height: height)
        let canvas = CGSize(width: size.width + height * 0.4, height: height)
        return UIGraphicsImageRenderer(size: canvas).image { _ in
            mask.draw(in: CGRect(origin: .zero, size: size))
        }.withRenderingMode(.alwaysTemplate)
    }

    private var voiceNoteSettings: some View {
        NavigationView {
            XauXatSettingsList(isForm: true) {
                Toggle("xauxat voice mask", isOn: $voiceNoteMaskEnabled)
                    .tint(xauXatChampagne(.light))
                if voiceNoteMaskEnabled {
                    Picker("Voice filter", selection: $voiceNotePreset) {
                        ForEach(XauXatVoiceMaskPreset.allCases.filter {
                            !$0.requiresPlus || plusEntitlements.isAuthorized(for: .advancedVoiceMasking)
                        }) { preset in
                            Group {
                                if preset == .stealth, let mask = voiceMaskGlyph {
                                    Label { Text(preset.name) } icon: { Image(uiImage: mask) }
                                } else {
                                    Text(preset.name)
                                }
                            }
                            .tag(preset)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("voice.note.preset")
                    Picker("Background sound", selection: $voiceNoteAmbience) {
                        Text("Off").tag(XauXatCallAmbience.off)
                        Text("Rain").tag(XauXatCallAmbience.rain)
                        Text("Outside").tag(XauXatCallAmbience.traffic)
                    }
                    .pickerStyle(.menu)
                    XauXatVoiceTestSection(preset: voiceNotePreset, ambience: voiceNoteAmbience)
                }
            }
            .navigationTitle("Voice effects")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showVoiceSettings = false }
                }
            }
            .onAppear {
                if voiceNotePreset.requiresPlus && !plusEntitlements.isAuthorized(for: .advancedVoiceMasking) {
                    voiceNotePreset = .veil
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func commandsButton() -> some View {
        Button {
            showCommandsMenu.toggle()
        } label: {
            Text(verbatim: "//")
                .font(.title3)
                .italic()
                .contentShape(Rectangle())
        }
        .disabled(!chat.chatInfo.sendMsgEnabled || chat.chatInfo.menuCommands.isEmpty)
        .frame(width: 25, height: 25)
        .tint(theme.colors.primary)
        .padding(.bottom, 2)
    }

    @ViewBuilder private func attachmentButton() -> some View {
        let b = Button {
            showChooseSource = true
        } label: {
            Image(systemName: "plus").font(.title2.weight(.medium))
        }
            .disabled(composeState.attachmentDisabled || codeLockCode != nil || !chat.chatInfo.sendMsgEnabled)
            .frame(width: 32, height: 44)
            .accessibilityLabel("Add attachment")
            .tint(composerIconColor)
        if im.secondaryIMFilter == nil,
           !chat.chatInfo.featureEnabled(.files) {
            b.disabled(true).onTapGesture {
                AlertManager.shared.showAlertMsg(
                    title: "Files and media prohibited!",
                    message: chat.chatInfo.groupInfo == nil ? nil : "Only group owners can enable files and media."
                )
            }
        } else {
            b
        }
    }

    private var composerIconColor: Color { xauXatChampagne(colorScheme) }

    private var voiceRecordingPaused: Bool {
        composeState.voiceMessageRecordingState == .finished
            && audioRecorder?.canResume == true
            && composeState.voiceMaskingState == .available
            && !composeState.inProgress
    }

    private var expressionsAllowStickers: Bool {
        im.secondaryIMFilter != nil || chat.chatInfo.featureEnabled(.files)
    }

    private var expressionsAllowSounds: Bool {
        chat.chatInfo.featureEnabled(.voice)
    }

    @MainActor private func openExpressions(_ kind: XauXatExpressionKind = .sticker) {
        guard !expressionSending, !voiceInteraction.active, !composeState.attachmentDisabled, codeLockCode == nil,
              chat.chatInfo.sendMsgEnabled, let user = chatModel.currentUser else { return }
        do {
            expressionLibrary = try XauXatExpressionLibrary.forProfile(user.userId)
            expressionKind = kind == .sticker && !expressionsAllowStickers ? .sound : kind
            stopPlayback.toggle()
            chatModel.stopPreviousRecPlay = nil
            hideKeyboard()
            keyboardVisible = false
            withAnimation(.easeInOut(duration: 0.2)) { showExpressions = true }
        } catch {
            let scope = xauXatStorageScope()
            AlertManager.shared.showAlert(Alert(
                title: Text("Could not open local pack"),
                message: Text("Try again, or reset this local pack to import your stickers and sounds again. Resetting removes only this profile's pack."),
                primaryButton: .destructive(Text("Reset local pack")) {
                    guard chatModel.currentUser?.userId == user.userId, xauXatStorageScope() == scope else { return }
                    let directory = getAppFilesDirectory().appendingPathComponent("expressions-\(user.userId)", isDirectory: true)
                    do {
                        if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
                        xauXatRemoveExpressionLibraryKey(userID: user.userId, scope: scope)
                        openExpressions(kind)
                    } catch {
                        AlertManager.shared.showAlertMsg(title: "Could not reset local pack")
                    }
                },
                secondaryButton: .cancel()
            ))
        }
    }

    private func closeExpressions() {
        showExpressions = false
        expressionLibrary = nil
    }

    @MainActor private func stageExpression(_ item: XauXatExpression, _ bytes: Data) {
        guard !expressionSending, !voiceInteraction.active, !composeState.attachmentDisabled, codeLockCode == nil,
              chat.chatInfo.sendMsgEnabled, let userID = chatModel.currentUser?.userId,
              let library = expressionLibrary else { return }
        let chatID = chat.id
        let scope = xauXatStorageScope()
        let conversationScope = draftChatId(chatID, chat.chatInfo.groupChatScope())
        let context = composeState.contextItem
        if item.kind == .sticker { expressionSending = true }
        Task { @MainActor in
            defer { expressionSending = false }
            guard userID == chatModel.currentUser?.userId, chat.id == chatID,
                  scope == xauXatStorageScope(), draftChatId(chat.id, chat.chatInfo.groupChatScope()) == conversationScope,
                  chat.chatInfo.sendMsgEnabled, !composeState.attachmentDisabled else { return }
            do {
                switch item.kind {
                case .sticker:
                    guard expressionsAllowStickers else { throw XauXatExpressionError.unavailable }
                    let sticker = try await library.stickerMessage(for: item, stored: bytes, maxBytes: XauXatExpressionLibrary.sentStickerBytes) {
                        await resizeImageToStrSize($0, maxDataSize: 8_000)
                    }
                    guard userID == chatModel.currentUser?.userId, chat.id == chatID,
                          scope == xauXatStorageScope(), chat.chatInfo.sendMsgEnabled,
                          draftChatId(chat.id, chat.chatInfo.groupChatScope()) == conversationScope,
                          !composeState.attachmentDisabled, expressionsAllowStickers else { return }
                    guard let file = saveFile(sticker.png, "sticker_\(UUID().uuidString).png", encrypted: privacyEncryptLocalFilesGroupDefault.get()) else {
                        throw XauXatExpressionError.unavailable
                    }
                    let info = chat.chatInfo
                    let quoted: Int64?
                    if case let .quotedItem(ci) = context { quoted = ci.id } else { quoted = nil }
                    let message = ComposedMessage(fileSource: file, quotedItemId: quoted, msgContent: .image(text: "", image: sticker.preview))
                    let sent = info.chatType == .local
                        ? await apiCreateChatItems(noteFolderId: info.apiId, composedMessages: [message])
                        : await apiSendMessages(type: info.chatType, id: info.apiId, scope: info.groupChatScope(), sendAsGroup: info.sendAsGroup,
                                                live: false, ttl: nil, sign: false, composedMessages: [message])
                    guard let sent, !sent.isEmpty else { removeFile(file.filePath); return }
                    try? library.markUsed(item)
                    guard userID == chatModel.currentUser?.userId, scope == xauXatStorageScope() else { return }
                    for ci in sent { chatModel.addChatItem(info, ci) }
                    if quoted != nil && composeState.contextItem == context { composeState.contextItem = .noContextItem }
                case .sound:
                    guard expressionsAllowSounds else { throw XauXatExpressionError.unavailable }
                    // A draft owns a new disposable copy; cancel/send must never
                    // remove or modify the reusable library asset.
                    let name = "sound_\(UUID().uuidString).m4a"
                    let url = getAppFilePath(name)
                    try bytes.write(to: url, options: [.atomic, .completeFileProtection])
                    _ = excludeFromSystemBackup(url)
                    // Strip the verified empty M4A region from old soundboard
                    // copies too. Never transcode or overwrite the library item.
                    AudioPlayer.removeContainerPadding(at: url)
                    resetLinkPreview()
                    voiceMessageRecordingTime = TimeInterval(item.duration)
                    composeState = composeState.copy(
                        preview: .voicePreview(recordingFileName: name, duration: item.duration),
                        voiceMessageRecordingState: .finished,
                        voiceMaskingState: .unavailable
                    )
                    try? library.markUsed(item)
                    closeExpressions()
                }
            } catch {
                AlertManager.shared.showAlertMsg(title: "Could not prepare media", message: LocalizedStringKey(XauXatExpressionError.unavailable.localizedDescription))
            }
        }
    }

    private var canConfigureCodeLockedText: Bool {
        composeState.contextItem == .noContextItem
            && codeLockCompatiblePreview
            && composeState.liveMessage == nil
            && chat.chatInfo.sendMsgEnabled
            && !chat.chatInfo.nextConnect
    }

    private var codeLockCompatiblePreview: Bool {
        switch composeState.preview {
        case .noPreview, .linkPreview: true
        case let .mediaPreviews(media):
            !media.isEmpty && media.allSatisfy { _, content in
                switch content {
                case .simpleImage, .animatedImage, .video: true
                case .none: false
                }
            }
        case .voicePreview:
            composeState.voiceMessageRecordingState == .finished
                && composeState.voiceMaskingState != .processing && !composeState.voiceListenOnce
        case .filePreview:
            true
        default: false
        }
    }

    private func configureCodeLock() {
        if codeLockCode != nil {
            codeLockCode = nil
            codeLockMaxAttempts = nil
            codeLockDestroyOnExhaustion = false
        } else if plusEntitlements.isAuthorized(for: .codeLockedContent) {
            clearCurrentDraft()
            showCodeLockSetup = true
        } else {
            showCodeLockPaywall = true
        }
    }

    private func codeLockButton() -> some View {
        Button(action: configureCodeLock) {
            Image(systemName: codeLockCode == nil ? "lock" : "lock.fill")
                .font(.system(size: 19, weight: .medium))
                .frame(width: 25, height: 25)
                .contentShape(Rectangle())
        }
        .tint(theme.colors.primary)
        .accessibilityLabel(codeLockCode == nil ? "Protect content with code" : "Remove content code")
        .accessibilityValue(
            codeLockCode == nil && !plusEntitlements.isAuthorized(for: .codeLockedContent)
                ? "Requires XauXat Plus"
                : ""
        )
    }

    private func codeLockStatusView() -> some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.fill")
                .font(.caption)
            Text(codeLockStatusText)
                .font(.subheadline.weight(.medium))
            Spacer()
            Button("Remove") {
                codeLockCode = nil
                codeLockMaxAttempts = nil
                codeLockDestroyOnExhaustion = false
            }
                .font(.subheadline)
        }
        .foregroundColor(theme.colors.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private var codeLockStatusText: String {
        guard let maximum = codeLockMaxAttempts else { return NSLocalizedString("Protected · unlimited attempts", comment: "code lock status") }
        return codeLockDestroyOnExhaustion
            ? String.localizedStringWithFormat(NSLocalizedString("Protected · destroys after %d attempts", comment: "code lock status"), maximum)
            : String.localizedStringWithFormat(NSLocalizedString("Protected · %d attempts", comment: "code lock status"), maximum)
    }

    private func sendMemberContactInvitation() {
        Task {
            do {
                await MainActor.run { hideKeyboard() }
                if let mc = connectCheckLinkPreview() {
                    await sending()
                    let contact = try await apiSendMemberContactInvitation(chat.chatInfo.apiId, mc)
                    await MainActor.run {
                        self.chatModel.updateContact(contact)
                        clearState()
                    }
                } else {
                    AlertManager.shared.showAlertMsg(title: "Empty message!")
                }
            } catch {
                await MainActor.run { composeState.inProgress = false }
                logger.error("ChatView.sendMemberContactInvitation error: \(error.localizedDescription)")
                AlertManager.shared.showAlertMsg(title: "Error sending member contact invitation", message: "Error: \(responseError(error))")
            }
        }
    }

    private func sendConnectPreparedContactRequest() {
        hideKeyboard()
        let empty = composeState.whitespaceOnly
        AlertManager.shared.showAlert(Alert(
            title: Text("Send contact request?"),
            message: Text("You will be able to send messages **only after your request is accepted**."),
            primaryButton: .default(
                Text(empty ? "Send request without message" : "Send request"),
                action: sendConnectPreparedContact
            ),
            secondaryButton:
                empty
                ? .cancel(Text("Add message"), action: hideKeyboard)
                : .cancel()
        ))
    }

    private func sendConnectPreparedContact() {
        Task {
            await MainActor.run { hideKeyboard() }
            await sending()
            let mc = connectCheckLinkPreview()
            let incognito = chat.chatInfo.profileChangeProhibited ? chat.chatInfo.incognito : incognitoDefault
            if let contact = await apiConnectPreparedContact(contactId: chat.chatInfo.apiId, incognito: incognito, msg: mc) {
                await MainActor.run {
                    self.chatModel.updateContact(contact)
                    clearState()
                }
            } else {
                await MainActor.run { composeState.inProgress = false }
            }
        }
    }

    private func connectPreparedGroup() {
        Task {
            await MainActor.run { hideKeyboard() }
            await sending()
            let mc = connectCheckLinkPreview()
            let incognito = chat.chatInfo.profileChangeProhibited ? chat.chatInfo.incognito : incognitoDefault
            if let (groupInfo, relayResults) = await apiConnectPreparedGroup(groupId: chat.chatInfo.apiId, incognito: incognito, msg: mc) {
                await MainActor.run {
                    self.chatModel.updateGroup(groupInfo)
                    self.chatModel.channelRelayHostnames.removeValue(forKey: groupInfo.groupId)
                    self.chatModel.groupMembers = relayResults.map { GMember($0.relayMember) }
                    self.chatModel.populateGroupMembersIndexes()
                    clearState()
                }
            } else {
                await MainActor.run { composeState.inProgress = false }
            }
        }
    }

    @inline(__always)
    private func connectCheckLinkPreview() -> MsgContent? {
        let msgText = composeState.message.trimmingCharacters(in: .whitespacesAndNewlines)
        return msgText.isEmpty ? nil : checkLinkPreview_(msgText)
    }

    @inline(__always)
    private func checkLinkPreview() -> MsgContent {
        checkLinkPreview_(composeState.message.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func checkLinkPreview_(_ msgText: String) -> MsgContent {
        switch (composeState.preview) {
        case let .linkPreview(linkPreview: linkPreview):
            if let parsedMsg = parseSimpleXMarkdown(msgText),
               let url = getMessageLinks(parsedMsg).url,
               let linkPreview = linkPreview,
               url == linkPreview.uri {
                return .link(text: msgText, preview: linkPreview)
            } else {
                return .text(msgText)
            }
        default:
            return .text(msgText)
        }
    }

    // Spec: spec/client/compose.md#addMediaContent
    private func addMediaContent(_ content: UploadContent) async {
        if let img = await resizeImageToStrSize(content.uiImage, maxDataSize: 14000) {
            var newMedia: [(String, UploadContent?)] = []
            if case var .mediaPreviews(media) = composeState.preview {
                media.append((img, content))
                newMedia = media
            } else {
                newMedia = [(img, content)]
            }
            await MainActor.run {
                composeState = composeState.copy(preview: .mediaPreviews(mediaPreviews: newMedia))
            }
        }
    }

    // When error occurs while converting video, remove media preview
    private func finishedPreprocessingMediaContent() {
        if case let .mediaPreviews(media) = composeState.preview, media.isEmpty {
            DispatchQueue.main.async {
                composeState = composeState.copy(preview: .noPreview)
            }
        }
    }

    private var maxFileSize: Int64 {
        // the user's active badge raises the limit, but not in incognito chats where no badge is presented
        let incognito = chat.chatInfo.profileChangeProhibited ? chat.chatInfo.incognito : incognitoDefault
        return xauXatMaxSendXFTPFileSize(incognito ? nil : chatModel.currentUser?.profile)
    }

    // Spec: spec/client/compose.md#sendLiveMessage
    private func sendLiveMessage() async {
        let typedMsg = composeState.message
        let lm = composeState.liveMessage
        if (composeState.sendEnabled || composeState.quoting)
            && (lm == nil || lm?.sentMsg == nil),
           let ci = await sendMessageAsync(typedMsg, live: true, ttl: nil) {
            await MainActor.run {
                composeState = composeState.copy(liveMessage: LiveMessage(chatItem: ci, typedMsg: typedMsg, sentMsg: typedMsg))
            }
        } else if lm == nil {
            let cItem = chatModel.addLiveDummy(chat.chatInfo)
            await MainActor.run {
                composeState = composeState.copy(liveMessage: LiveMessage(chatItem: cItem, typedMsg: typedMsg, sentMsg: nil))
            }
        }
    }

    // Spec: spec/client/compose.md#updateLiveMessage
    private func updateLiveMessage() async {
        let typedMsg = composeState.message
        if let liveMessage = composeState.liveMessage {
            if let sentMsg = liveMessageToSend(liveMessage, typedMsg),
               let ci = await sendMessageAsync(sentMsg, live: true, ttl: nil) {
                await MainActor.run {
                    composeState = composeState.copy(liveMessage: LiveMessage(chatItem: ci, typedMsg: typedMsg, sentMsg: sentMsg))
                }
            } else if liveMessage.typedMsg != typedMsg {
                await MainActor.run {
                    var lm = liveMessage
                    lm.typedMsg = typedMsg
                    composeState = composeState.copy(liveMessage: lm)
                }
            }
        }
    }

    // Spec: spec/client/compose.md#liveMessageToSend
    private func liveMessageToSend(_ lm: LiveMessage, _ t: String) -> String? {
        let s = t != lm.typedMsg ? truncateToWords(t) : t
        return s != lm.sentMsg && (lm.sentMsg != nil || !s.isEmpty) ? s : nil
    }

    private func truncateToWords(_ s: String) -> String {
        var acc = ""
        var word = ""
        for c in s {
            if c.isLetter || c.isNumber {
                word = word + String(c)
            } else {
                acc = acc + word + String(c)
                word = ""
            }
        }
        return acc
    }

    @ViewBuilder func previewView() -> some View {
        switch composeState.preview {
        case .noPreview:
            EmptyView()
        case let .linkPreview(linkPreview: preview):
            ComposeLinkView(
                linkPreview: preview,
                cancelPreview: cancelLinkPreview,
                cancelEnabled: !composeState.inProgress
            )
            Divider()
        case let .chatLinkPreview(chatLink, _):
            ComposeChatLinkView(
                chatLink: chatLink,
                cancelPreview: {
                    composeState = composeState.copy(preview: .noPreview)
                },
                cancelEnabled: !composeState.inProgress
            )
            Divider()
        case let .mediaPreviews(mediaPreviews: media):
            ComposeImageView(
                images: media.map { (img, _) in img },
                showsOneTimePhotoControls: chat.chatInfo.chatType != .local && media.contains { (_, content) in
                    guard let content else { return false }
                    return switch content {
                    case .simpleImage, .animatedImage: true
                    default: false
                    }
                },
                sendMode: $composeState.photoSendMode,
                allowSave: $composeState.allowOneTimePhotoSave,
                requestPlus: { showCodeLockPaywall = true },
                cancelImage: {
                    composeState = composeState.copy(preview: .noPreview)
                    chosenMedia = []
                },
                cancelEnabled: !composeState.editing && !composeState.inProgress)
            Divider()
        case let .voicePreview(recordingFileName, _):
            if composeState.voiceMessageRecordingState == .finished {
                ComposeVoiceView(
                    recordingFileName: recordingFileName,
                    recordingTime: $voiceMessageRecordingTime,
                    recordingState: $composeState.voiceMessageRecordingState,
                    maskingState: $composeState.voiceMaskingState,
                    recordingLevels: voiceRecordingLevels,
                    resumeRecording: voiceRecordingPaused ? resumeVoiceMessageRecording : nil,
                    listenOnce: canSetVoiceListenOnce ? $composeState.voiceListenOnce : nil,
                    sendPausedRecording: voiceRecordingPaused ? { sendMessage(ttl: nil) } : nil,
                    applyVoiceMask: applyVoiceMask,
                    cancelVoiceMessage: {
                        cancelVoiceMessageRecording($0)
                        clearState()
                    },
                    cancelEnabled: !composeState.editing && !composeState.inProgress && composeState.voiceMaskingState != .processing,
                    stopPlayback: $stopPlayback
                )
                Divider()
            }
        case let .filePreview(fileName, _):
            ComposeFileView(
                fileName: fileName,
                cancelFile: {
                    composeState = composeState.copy(preview: .noPreview)
                },
                cancelEnabled: !composeState.editing && !composeState.inProgress)
            Divider()
        }
    }

    private func msgNotAllowedView(_ reason: LocalizedStringKey, icon: String) -> some View {
        HStack {
            Image(systemName: icon).foregroundColor(theme.colors.secondary)
            Text(reason).italic()
        }
        .padding(12)
        .frame(minHeight: 54)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.thinMaterial)
    }

    private func contextSendMessageToConnect(_ s: LocalizedStringKey) -> some View {
        HStack {
            Image(systemName: "message")
                .foregroundColor(theme.colors.secondary)
            Text(s)
        }
        .padding(12)
        .frame(minHeight: 54)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ToolbarMaterial.material(toolbarMaterial))
    }

    @ViewBuilder private func contextItemView() -> some View {
        switch composeState.contextItem {
        case .noContextItem:
            EmptyView()
        case let .quotedItem(chatItem: quotedItem):
            ContextItemView(
                chat: chat,
                contextItems: [quotedItem],
                contextIcon: "arrowshape.turn.up.left",
                cancelContextItem: { composeState = composeState.copy(contextItem: .noContextItem) }
            )
            Divider()
        case let .editingItem(chatItem: editingItem):
            ContextItemView(
                chat: chat,
                contextItems: [editingItem],
                contextIcon: "pencil",
                cancelContextItem: { clearState() }
            )
            Divider()
        case let .forwardingItems(chatItems, _):
            ContextItemView(
                chat: chat,
                contextItems: chatItems,
                contextIcon: "arrowshape.turn.up.forward",
                cancelContextItem: { composeState = composeState.copy(contextItem: .noContextItem) }
            )
            Divider()
        }
    }

    // Spec: spec/client/compose.md#sendMessage
    private func sendMessage(ttl: Int?, sign: Bool = false) {
        guard canSubmitMessage else { return }
        if composeState.voicePreview, !composeState.editing {
            switch composeState.voiceMaskingState {
            case .processing: return
            case .available:
                guard composeState.voiceMessageRecordingState == .finished, !composeState.inProgress,
                      let fileName = composeState.voiceMessageRecordingFileName else { return }
                if voiceNoteMaskEnabled {
                    let preset = voiceNotePreset.requiresPlus && !plusEntitlements.isAuthorized(for: .advancedVoiceMasking)
                        ? XauXatVoiceMaskPreset.veil : voiceNotePreset
                    prepareVoiceEffects(preset, ambience: voiceNoteAmbience) {
                        performSendMessage(ttl: ttl, sign: sign)
                    }
                } else {
                    let userID = chatModel.currentUser?.userId
                    let scope = xauXatStorageScope()
                    AlertManager.shared.showAlert(Alert(
                        title: Text("Send voice message without Voice Mask?"),
                        message: Text("The recipient will hear your original voice."),
                        primaryButton: .default(Text("Send without Voice Mask")) {
                            guard voiceRecordingViewVisible, scenePhase == .active, chatModel.chatId == chat.chatInfo.id,
                                  chatModel.currentUser?.userId == userID, xauXatStorageScope() == scope,
                                  composeState.voiceMessageRecordingFileName == fileName,
                                  !voiceNoteMaskEnabled, !composeState.inProgress,
                                  composeState.voiceMaskingState == .available else { return }
                            performSendMessage(ttl: ttl, sign: sign)
                        },
                        secondaryButton: .cancel(Text("Keep draft"))
                    ))
                }
                return
            case .applied, .unavailable: break
            }
        }
        performSendMessage(ttl: ttl, sign: sign)
    }

    // Keep an ordinary text draft editable until the foreground recovery has
    // reopened the store. Only this tap, in this visible chat, may submit it.
    @MainActor
    private func waitForTextSession(ttl: Int?, sign: Bool) {
        guard let destination = photoDestination, chatModel.chatId == chat.id,
              !composeState.inProgress, !composeState.empty else { return }
        let token = UUID()
        let message = composeState.message
        let context = composeState.contextItem
        let budget: TimeInterval = 8
        let deadline = ProcessInfo.processInfo.systemUptime + budget
        pendingTextSend = token
        Task { @MainActor in
            @MainActor func stillCurrent() -> Bool {
                pendingTextSend == token && chatModel.chatId == destination.chatId && photoDestination == destination
                    && scenePhase == .active && xauXatAppIsForeground() && chat.chatInfo.sendMsgEnabled && codeLockCode == nil
                    && composeState.message == message && composeState.contextItem == context
                    && composeState.noPreview && composeState.retryableMessageDraft && !composeState.inProgress
            }
            // Stop waiting independently of the shared recovery. A delayed
            // success must never submit after timeout, editing or navigation.
            let timeout = Task { @MainActor in
                do { try await Task.sleep(nanoseconds: UInt64(budget * 1_000_000_000)) } catch { return }
                guard pendingTextSend == token else { return }
                if stillCurrent() { showSendSessionError() }
                pendingTextSend = nil
            }
            defer {
                timeout.cancel()
                if pendingTextSend == token { pendingTextSend = nil }
            }
            guard stillCurrent() else { return }
            if xauXatRecoverySessionState() == .suspended {
                do { try await XauXatConnectionRecoveryManager.shared.reconnect(.all, reason: .foreground) }
                catch {
                    if stillCurrent() { showSendSessionError(error) }
                    return
                }
            }
            guard stillCurrent() else { return }
            guard ProcessInfo.processInfo.systemUptime < deadline, xauXatRecoverySessionState() == .running else {
                showSendSessionError()
                return
            }
            pendingTextSend = nil
            _ = await sendMessageAsync(nil, live: false, ttl: ttl, sign: sign)
        }
    }

    private func performSendMessage(ttl: Int?, sign: Bool = false) {
        guard pendingTextSend == nil else { return }
        if chat.chatInfo.chatType == .direct, codeLockCode == nil, composeState.noPreview,
           composeState.retryableMessageDraft, xauXatRecoverySessionState() != .running {
            waitForTextSession(ttl: ttl, sign: sign)
            return
        }
        // Hand off the snapshot synchronously. A late result must never clear
        // whatever the user is composing now, even after reopening the chat.
        if codeLockCode == nil, chat.chatInfo.chatType == .direct, let media = composeState.newPhotos {
            guard !composeState.inProgress, chatModel.chatId == chat.id, let destination = photoDestination else { return }
            let draft = composeState
            clearCurrentDraft()
            clearState()
            chatModel.submitPhotos(draft, media: media, to: destination, ttl: ttl, sign: sign)
            return
        }
        if composeState.empty && composeState.contextItem == .noContextItem && composeState.liveMessage == nil { return }
        logger.debug("ChatView sendMessage")
        Task {
            logger.debug("ChatView sendMessage: in Task")
            _ = await sendMessageAsync(nil, live: false, ttl: ttl, sign: sign)
        }
    }

    // Spec: spec/client/compose.md#sendMessageAsync
    private func sendMessageAsync(_ text: String?, live: Bool, ttl: Int?, sign: Bool = false) async -> ChatItem? {
        guard !live || !composeState.voicePreview else { return nil }
        let submittedDraftRevision = !live && composeState.retryableMessageDraft ? chatModel.draftRevision : nil
        let submittingVaultItem = !live && chat.chatInfo.chatType == .local
        let submittedChatId = draftChatId(chat.id, chat.chatInfo.groupChatScope())
        // Leaving the chat clears the code before the send can finish.
        let protectedSubmission = codeLockCode != nil
        let submittedDraft = composeState
        let handoff = textHandoff
        let attachmentPreparationStarted = ProcessInfo.processInfo.systemUptime
        let voiceDraftFileName = composeState.voiceMessageRecordingFileName
        var sent: ChatItem?
        let msgText = text ?? composeState.message
        let liveMessage = composeState.liveMessage
        let protectedText: MsgContent?
        if codeLockCode != nil {
            guard !live, codeLockCompatiblePreview, composeState.contextItem == .noContextItem else {
                await MainActor.run {
                    AlertManager.shared.showAlertMsg(
                        title: "Cannot protect this content",
                        message: "Code-Locked Content cannot be combined with editing, forwarding, replies, or live messages."
                    )
                }
                return nil
            }
        }
        if let code = codeLockCode, composeState.noPreview {
            do {
                let maxAttempts = codeLockMaxAttempts
                let destroyAfterMaxAttempts = codeLockDestroyOnExhaustion
                let wireText = try await Task.detached(priority: .userInitiated) {
                    try XauXatCodeLockedEnvelope.seal(
                        XauXatCodeLockedPayload(text: msgText),
                        code: code,
                        maxAttempts: maxAttempts,
                        destroyAfterMaxAttempts: destroyAfterMaxAttempts
                    ).wireText()
                }.value
                protectedText = .text(wireText)
            } catch {
                await MainActor.run {
                    AlertManager.shared.showAlertMsg(
                        title: "Could not protect message",
                        message: "The message was not sent. Please try again."
                    )
                }
                return nil
            }
        } else {
            protectedText = nil
        }
        let mentions = codeLockCode == nil ? composeState.memberMentions : [:]
        if !live {
            if liveMessage != nil { composeState = composeState.copy(liveMessage: nil) }
            await sending(handingOff: text == nil && allowsTypingWhileSending ? msgText : nil)
        }
        if case let .forwardingItems(chatItems, fromChatInfo) = composeState.contextItem {
            sent = await forwardItems(chatItems, fromChatInfo, ttl).last
            // A rejected batch must never send a standalone comment. Local
            // notes do not support quotes, so only quote remote forwards.
            if let forwarded = sent, !composeState.message.isEmpty {
                let quote = submittingVaultItem ? nil : forwarded.id
                _ = await send(checkLinkPreview(), quoted: quote, live: false, ttl: ttl, mentions: mentions, sign: sign)
            }
        } else if case let .editingItem(ci) = composeState.contextItem {
            sent = await updateMessage(ci, live: live)
        } else if let liveMessage = liveMessage, liveMessage.sentMsg != nil {
            sent = await updateMessage(liveMessage.chatItem, live: live)
        } else {
            var quoted: Int64? = nil
            if case let .quotedItem(chatItem: quotedItem) = composeState.contextItem {
                quoted = quotedItem.id
            }

            switch (composeState.preview) {
            case .noPreview:
                sent = await send(protectedText ?? .text(msgText), quoted: quoted, live: live, ttl: ttl, mentions: mentions, sign: sign)
            case .linkPreview:
                // The field may already hold the next message, so send the submitted text.
                sent = await send(checkLinkPreview_(msgText.trimmingCharacters(in: .whitespacesAndNewlines)), quoted: quoted, live: live, ttl: ttl, mentions: mentions, sign: sign)
            case let .chatLinkPreview(chatLink, ownerSig):
                let linkStr = chatLink.connLinkStr
                let text = msgText.isEmpty ? linkStr : msgText + "\n" + linkStr
                sent = await send(.chat(text: text, chatLink: chatLink, ownerSig: ownerSig), quoted: quoted, live: live, ttl: ttl, mentions: mentions, sign: sign)
            case let .mediaPreviews(media):
                let last = media.count - 1
                var msgs: [ComposedMessage] = []
                if last >= 0 {
                    for i in 0..<last {
                        if i > 0 {
                            // Sleep to allow `progressByTimeout` update be rendered
                            try? await Task.sleep(nanoseconds: 100_000000)
                        }
                        if let (fileSource, msgContent) = await mediaContent(media[i], text: "") {
                            msgs.append(ComposedMessage(fileSource: fileSource, msgContent: msgContent))
                        }
                    }
                    if let (fileSource, msgContent) = await mediaContent(media[last], text: msgText) {
                        msgs.append(ComposedMessage(fileSource: fileSource, quotedItemId: quoted, msgContent: msgContent))
                    }
                }
                if msgs.isEmpty || (codeLockCode != nil && msgs.count != media.count) {
                    for message in msgs {
                        if let fileName = message.fileSource?.filePath {
                            removeFile(fileName)
                        }
                    }
                    await MainActor.run {
                        composeState.inProgress = false
                        AlertManager.shared.showAlertMsg(
                            title: codeLockCode == nil ? "Could not prepare media" : "Could not protect media",
                            message: "Nothing was sent. Please try again."
                        )
                    }
                    return nil
                }
                sent = await send(msgs, live: live, ttl: ttl, sign: sign).last

            case let .voicePreview(recordingFileName, duration):
                stopPlayback.toggle()
                audioRecorder?.stop()
                audioRecorder = nil
                guard AudioPlayer.hasPlayableVoiceMessage(at: getAppFilePath(recordingFileName), declaredDuration: TimeInterval(duration)) else {
                    await MainActor.run {
                        composeState.inProgress = false
                        AlertManager.shared.showAlertMsg(title: "Could not prepare audio", message: "The recording is incomplete. Please record it again.")
                    }
                    return nil
                }
                let outgoingFile: CryptoFile
                if let code = codeLockCode {
                    guard let file = await saveXauXatCodeLockedAudio(
                        recordingFileName: recordingFileName,
                        duration: duration,
                        code: code,
                        maxAttempts: codeLockMaxAttempts,
                        destroyAfterMaxAttempts: codeLockDestroyOnExhaustion,
                        caption: msgText
                    ) else {
                        await MainActor.run {
                            composeState.inProgress = false
                            AlertManager.shared.showAlertMsg(
                                title: "Could not protect audio",
                                message: "Nothing was sent. Please try again."
                            )
                        }
                        return nil
                    }
                    outgoingFile = file
                    sent = await send(
                        .voice(text: XauXatCodeLockedEnvelope.fileWireText(kind: .audio), duration: 0),
                        quoted: quoted,
                        file: file,
                        ttl: ttl,
                        mentions: [:],
                        sign: sign
                    )
                } else {
                    let listenOnce = composeState.voiceListenOnce && canSetVoiceListenOnce
                    guard let file = voiceCryptoFile(recordingFileName, listenOnce: listenOnce) else {
                        await MainActor.run {
                            composeState.inProgress = false
                            AlertManager.shared.showAlertMsg(title: "Could not prepare audio", message: "Nothing was sent. Please try again.")
                        }
                        return nil
                    }
                    outgoingFile = file
                    sent = await send(.voice(text: msgText, duration: duration), quoted: quoted, file: file, ttl: ttl, mentions: mentions, sign: sign)
                }
                guard sent != nil else {
                    await MainActor.run { composeState.inProgress = false }
                    return nil
                }
                if outgoingFile.filePath != recordingFileName { removeFile(recordingFileName) }
            case let .filePreview(_, file):
                if let code = codeLockCode {
                    guard let savedFile = await saveXauXatCodeLockedFile(
                        url: file,
                        code: code,
                        maxAttempts: codeLockMaxAttempts,
                        destroyAfterMaxAttempts: codeLockDestroyOnExhaustion,
                        caption: msgText
                    ) else {
                        await MainActor.run {
                            composeState.inProgress = false
                            AlertManager.shared.showAlertMsg(
                                title: "Could not protect file",
                                message: "Nothing was sent. Please try again."
                            )
                        }
                        return nil
                    }
                    sent = await send(
                        .file(XauXatCodeLockedEnvelope.fileWireText(kind: .file)),
                        quoted: quoted,
                        file: savedFile,
                        live: live,
                        ttl: ttl,
                        mentions: [:],
                        sign: sign
                    )
                } else if let savedFile = saveFileFromURL(file) {
                    sent = await send(.file(msgText), quoted: quoted, file: savedFile, live: live, ttl: ttl, mentions: mentions, sign: sign)
                }
            }
        }
        await MainActor.run {
            defer { textHandoff.cancel() }
            if let submittedDraftRevision {
                if sent != nil, chatModel.draftRevision == submittedDraftRevision {
                    clearCurrentDraft(for: submittedChatId)
                }
                // The chat was closed before the send ended. Keep what was not
                // sent as its draft, unless something newer took that place.
                if !protectedSubmission, let leftText = handoff.leftText, saveLastDraft, chatModel.draft == nil {
                    var unsent = sent == nil ? submittedDraft : ComposeState()
                    unsent.message = sent == nil ? leftText : String(leftText.dropFirst(handoff.submitted?.count ?? leftText.count))
                    if !unsent.message.isEmpty || !unsent.noPreview {
                        chatModel.draft = unsent
                        chatModel.draftChatId = submittedChatId
                    }
                }
                guard submittedChatId == draftChatId(chat.id, chat.chatInfo.groupChatScope()) else { return }
                guard sent != nil else {
                    composeState.inProgress = false
                    return
                }
            }
            // Files, media and forwards have transient selections outside
            // the text draft store. Keep them editable on a rejected write.
            if submittingVaultItem, sent == nil {
                if submittedChatId == draftChatId(chat.id, chat.chatInfo.groupChatScope()) {
                    composeState.inProgress = false
                }
                return
            }
            let wasForwarding = composeState.forwarding
            let typedWhileSending = textHandoff.finish(composeState.message)
            clearState(live: live)
            if !typedWhileSending.isEmpty {
                composeState.message = typedWhileSending
                selectedRange = NSRange(location: typedWhileSending.utf16.count, length: 0)
            }
            if wasForwarding,
               chatModel.draftChatId == draftChatId(chat.chatInfo.id, chat.chatInfo.groupChatScope()),
               let draft = chatModel.draft {
                composeState = draft
            }
        }
        return sent

        func mediaContent(_ media: (String, UploadContent?), text: String) async -> (CryptoFile?, MsgContent)? {
            let (previewImage, uploadContent) = media
            switch uploadContent {
            case let .simpleImage(image):
                if let code = codeLockCode {
                    guard let prepared = await saveXauXatCodeLockedPhoto(
                        image,
                        animated: false,
                        code: code,
                        maxAttempts: codeLockMaxAttempts,
                        destroyAfterMaxAttempts: codeLockDestroyOnExhaustion,
                        caption: text,
                        allowSave: composeState.allowOneTimePhotoSave
                    ), let protectedPreview = xauxatCodeLockedPhotoPreview() else { return nil }
                    return (
                        prepared.file,
                        .xauXatImage(
                            text: XauXatCodeLockedEnvelope.fileWireText(kind: .image),
                            image: protectedPreview,
                            privacy: prepared.privacy
                        )
                    )
                }
                guard let (file, content) = composeState.preparePhoto(media, text: text, inVault: chat.chatInfo.chatType == .local) else { return nil }
                return (file, content)
            case let .animatedImage(image):
                if let code = codeLockCode {
                    guard let prepared = await saveXauXatCodeLockedPhoto(
                        image,
                        animated: true,
                        code: code,
                        maxAttempts: codeLockMaxAttempts,
                        destroyAfterMaxAttempts: codeLockDestroyOnExhaustion,
                        caption: text,
                        allowSave: composeState.allowOneTimePhotoSave
                    ), let protectedPreview = xauxatCodeLockedPhotoPreview() else { return nil }
                    return (
                        prepared.file,
                        .xauXatImage(
                            text: XauXatCodeLockedEnvelope.fileWireText(kind: .image),
                            image: protectedPreview,
                            privacy: prepared.privacy
                        )
                    )
                }
                guard let (file, content) = composeState.preparePhoto(media, text: text, inVault: chat.chatInfo.chatType == .local) else { return nil }
                return (file, content)
            case let .video(_, url, duration):
                if let code = codeLockCode {
                    guard let file = await saveXauXatCodeLockedVideo(
                        url: url,
                        duration: duration,
                        code: code,
                        maxAttempts: codeLockMaxAttempts,
                        destroyAfterMaxAttempts: codeLockDestroyOnExhaustion,
                        caption: text
                    ), let protectedPreview = xauxatCodeLockedVideoPreview() else { return nil }
                    chatModel.filesToDelete.remove(url)
                    return (
                        file,
                        .video(
                            text: XauXatCodeLockedEnvelope.fileWireText(kind: .video),
                            image: protectedPreview,
                            duration: 0
                        )
                    )
                }
                return (moveTempFileFromURL(url), .video(text: text, image: previewImage, duration: duration))
            case .none:
                return nil
            }
        }

        func updateMessage(_ ei: ChatItem, live: Bool) async -> ChatItem? {
            if let oldMsgContent = ei.content.msgContent {
                do {
                    let mc = updateMsgContent(oldMsgContent)
                    if mc != oldMsgContent || (ei.meta.itemLive ?? false) {
                        let chatItem = try await apiUpdateChatItem(
                            type: chat.chatInfo.chatType,
                            id: chat.chatInfo.apiId,
                            scope: chat.chatInfo.groupChatScope(),
                            itemId: ei.id,
                            updatedMessage: UpdatedMessage(msgContent: mc, mentions: composeState.memberMentions),
                            live: live
                        )
                        await MainActor.run {
                            _ = self.chatModel.upsertChatItem(self.chat.chatInfo, chatItem)
                        }
                        return chatItem
                    } else {
                        return nil
                    }
                } catch {
                    logger.error("ChatView.sendMessage error: \(error.localizedDescription)")
                    AlertManager.shared.showAlertMsg(title: "Error updating message", message: "Error: \(responseError(error))")
                }
            }
            return nil
        }

        func updateMsgContent(_ msgContent: MsgContent) -> MsgContent {
            switch msgContent {
            case .text:
                return checkLinkPreview()
            case .link:
                return checkLinkPreview()
            case .image(_, let image):
                return .image(text: msgText, image: image)
            case let .xauXatImage(_, image, privacy):
                return .xauXatImage(text: msgText, image: image, privacy: privacy)
            case .video(_, let image, let duration):
                return .video(text: msgText, image: image, duration: duration)
            case .voice(_, let duration):
                return .voice(text: msgText, duration: duration)
            case .file:
                return .file(msgText)
            case .report(_, let reason):
                return .report(text: msgText, reason: reason)
            case let .chat(_, chatLink, ownerSig):
                let text = msgText.isEmpty ? chatLink.connLinkStr : msgText + "\n" + chatLink.connLinkStr
                return .chat(text: text, chatLink: chatLink, ownerSig: ownerSig)
            case .unknown(let type, _):
                return .unknown(type: type, text: msgText)
            }
        }

        func voiceCryptoFile(_ fileName: String, listenOnce: Bool) -> CryptoFile? {
            let encrypt = privacyEncryptLocalFilesGroupDefault.get()
            guard encrypt || listenOnce else { return CryptoFile.plain(fileName) }

            let url = getAppFilePath(fileName)
            let prefix = listenOnce ? xauXatVoiceOncePrefix + UUID().uuidString : "voice"
            let toFile = generateNewFileName(prefix, "m4a")
            let toUrl = getAppFilePath(toFile)
            do {
                if encrypt {
                    let cfArgs = try encryptCryptoFile(fromPath: url.path, toPath: toUrl.path)
                    return CryptoFile(filePath: toFile, cryptoArgs: cfArgs)
                }
                try FileManager.default.copyItem(at: url, to: toUrl)
                _ = excludeFromSystemBackup(toUrl)
                return CryptoFile.plain(toFile)
            } catch {
                removeFile(toUrl)
                return nil
            }
        }

        func send(_ mc: MsgContent, quoted: Int64?, file: CryptoFile? = nil, live: Bool = false, ttl: Int?, mentions: [String: Int64], sign: Bool = false) async -> ChatItem? {
            await send(
                [ComposedMessage(fileSource: file, quotedItemId: quoted, msgContent: mc, mentions: mentions)],
                live: live,
                ttl: ttl,
                sign: sign
            ).first
        }

        func send(_ msgs: [ComposedMessage], live: Bool, ttl: Int?, sign: Bool = false) async -> [ChatItem] {
            if msgs.contains(where: { $0.fileSource != nil }) {
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - attachmentPreparationStarted) * 1000)
                logger.info("Attachment prepared in \(elapsed, privacy: .public) ms")
            }
            if let chatItems = chat.chatInfo.chatType == .local
                ? await apiCreateChatItems(noteFolderId: chat.chatInfo.apiId, composedMessages: msgs)
                : await apiSendMessages(
                    type: chat.chatInfo.chatType,
                    id: chat.chatInfo.apiId,
                    scope: chat.chatInfo.groupChatScope(),
                    sendAsGroup: chat.chatInfo.sendAsGroup,
                    live: live,
                    ttl: ttl,
                    sign: sign,
                    composedMessages: msgs
                ) {
                await MainActor.run {
                    chatModel.removeLiveDummy(animated: false)
                    for chatItem in chatItems {
                        chatModel.addChatItem(chat.chatInfo, chatItem)
                    }
                }
                return chatItems
            }
            for msg in msgs {
                if let file = msg.fileSource, file.filePath != voiceDraftFileName {
                    removeFile(file.filePath)
                }
            }
            return []
        }

        func forwardItems(_ forwardedItems: [ChatItem], _ fromChatInfo: ChatInfo, _ ttl: Int?) async -> [ChatItem] {
            let forwardedItems = forwardedItems.filter { !xauXatIsOneTimeVoice($0) }
            guard !forwardedItems.isEmpty else { return [] }
            if let chatItems = await apiForwardChatItems(
                toChatType: chat.chatInfo.chatType,
                toChatId: chat.chatInfo.apiId,
                toScope: chat.chatInfo.groupChatScope(),
                sendAsGroup: chat.chatInfo.groupInfo.map { $0.useRelays && $0.membership.memberRole >= .owner } ?? false,
                fromChatType: fromChatInfo.chatType,
                fromChatId: fromChatInfo.apiId,
                fromScope: fromChatInfo.groupChatScope(),
                itemIds: forwardedItems.map { $0.id },
                ttl: ttl
            ) {
                await MainActor.run {
                    for chatItem in chatItems {
                        chatModel.addChatItem(chat.chatInfo, chatItem)
                    }
                    if forwardedItems.count != chatItems.count {
                        showAlert(
                            String.localizedStringWithFormat(
                                NSLocalizedString("%d messages not forwarded", comment: "alert title"),
                                forwardedItems.count - chatItems.count
                            ),
                            message: NSLocalizedString("Messages were deleted after you selected them.", comment: "alert message")
                        )
                    }
                }
                return chatItems
            } else {
                return []
            }
        }
    }

    func sending(handingOff submitted: String? = nil) async {
        await MainActor.run {
            if let submitted { textHandoff.begin(submitted) }
            composeState.inProgress = true
        }
    }

    // Only a plain text message can be told apart from what is typed after it.
    private var allowsTypingWhileSending: Bool {
        guard composeState.liveMessage == nil, !composeState.editing, !composeState.forwarding else { return false }
        switch composeState.preview {
        case .noPreview, .linkPreview: return true
        default: return false
        }
    }

    // Spec: spec/client/compose.md#startVoiceMessageRecording
    private func beginVoiceMessageRecording(locked: Bool) {
        guard voiceRecordingViewVisible, scenePhase == .active, !expressionSending, chat.chatInfo.sendMsgEnabled,
              chat.chatInfo.featureEnabled(.voice), !composeState.inProgress,
              composeState.noPreview,
              let requestID = voiceInteraction.begin(locked: locked) else { return }
        closeExpressions()
        voiceSendOnFinish = false
        composeState.voiceListenOnce = false
        voiceMessageRecordingTime = 0
        voiceRecordingLevels = []
        Task { await startVoiceMessageRecording(requestID: requestID) }
    }

    private func moveVoiceMessageRecording(x: Double, y: Double) {
        switch voiceInteraction.move(x: x, y: y) {
        case .cancel:
            discardVoiceMessageRecording()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .lock:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        default: break
        }
    }

    private func releaseVoiceMessageRecording(_ touch: VoiceRecordingTouchTiming) {
        switch voiceInteraction.release(touch: touch) {
        case .finish:
            voiceSendOnFinish = true
            finishVoiceMessageRecording()
        case .cancel: discardVoiceMessageRecording()
        default: break
        }
    }

    private func cancelVoiceMessageTouch(_ touch: VoiceRecordingTouchTiming) {
        // Queued OS cancellation must not keep capture from after an
        // unconfirmed hold ended. Locked recordings retain their preview.
        if voiceInteraction.phase == .holding {
            switch voiceInteraction.release(touch: touch) {
            case .finish: finishVoiceMessageRecording()
            case .cancel: discardVoiceMessageRecording()
            default: break
            }
        } else if voiceInteraction.active {
            finishVoiceMessageRecording()
        }
    }

    private func discardVoiceMessageRecording() {
        voiceSendOnFinish = false
        composeState.voiceListenOnce = false
        cancelCurrentVoiceRecording()
        composeState = composeState.copy(preview: .noPreview, voiceMessageRecordingState: .noRecording, voiceMaskingState: .unavailable)
        voiceMessageRecordingTime = nil
        voiceRecordingLevels = []
    }

    private func startVoiceMessageRecording(requestID: UUID) async {
        guard voiceInteraction.requestID == requestID else { return }
        let fileName = generateNewFileName("voice-\(requestID.uuidString)", "m4a")
        chatModel.stopPreviousRecPlay = getAppFilePath(fileName)
        let recorder = AudioRecorder(onTimer: { _ in }, onFinishRecording: {})
        bindVoiceRecorder(recorder)
        audioRecorder = recorder
        let recStartError = await recorder.start(fileName: fileName, shouldStart: {
            voiceInteraction.requestID == requestID && voiceInteraction.active && voiceRecordingViewVisible && scenePhase == .active && chat.chatInfo.sendMsgEnabled && chat.chatInfo.featureEnabled(.voice) && chatModel.stopPreviousRecPlay == getAppFilePath(fileName)
        })
        guard voiceInteraction.requestID == requestID else {
            recorder.stop()
            removeFile(fileName)
            return
        }
        if let recStartError {
            voiceInteraction.reset()
            audioRecorder = nil
            removeFile(fileName)
            switch recStartError {
            case .cancelled: break
            case .permission:
                AlertManager.shared.showAlert(Alert(
                    title: Text("No permission to record voice message"),
                    message: Text("To record voice message please grant permission to use Microphone."),
                    primaryButton: .default(Text("Open Settings")) {
                        DispatchQueue.main.async {
                            UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!, options: [:], completionHandler: nil)
                        }
                    },
                    secondaryButton: .cancel()
                ))
            case let .error(error):
                AlertManager.shared.showAlertMsg(
                    title: "Unable to record voice message",
                    message: "Error: \(error)"
                )
            }
        } else {
            guard voiceInteraction.started(requestID) else { return }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            composeState = composeState.copy(
                preview: .voicePreview(recordingFileName: fileName, duration: 0),
                voiceMessageRecordingState: .recording,
                voiceMaskingState: .available
            )
        }
    }

    private func bindVoiceRecorder(_ recorder: AudioRecorder) {
        recorder.owner = voiceRecordingOwner
        recorder.onTimer = { voiceMessageRecordingTime = $0 }
        recorder.onFinishRecording = finishVoiceMessageRecording
        recorder.onFinishing = finishVoiceMessageRecording
        recorder.onLevel = { level in
            voiceRecordingLevels.append(level)
            if voiceRecordingLevels.count > 40 { voiceRecordingLevels.removeFirst() }
        }
    }

    // Spec: spec/client/compose.md#finishVoiceMessageRecording
    private func finishVoiceMessageRecording() {
        guard finishingVoiceFileName == nil else { return }
        let sendOnFinish = voiceSendOnFinish
        voiceSendOnFinish = false
        guard voiceInteraction.ready || composeState.voiceMessageRecordingState == .recording else {
            if voiceInteraction.active { discardVoiceMessageRecording() }
            return
        }
        guard let recorder = audioRecorder, let fileName = composeState.voiceMessageRecordingFileName else {
            updateComposeVMRFinished()
            return
        }
        guard recorder.owner == voiceRecordingOwner else { return }
        finishingVoiceFileName = fileName
        let finalization = recorder.pause()
        voiceInteraction.prepareToFinish()
        voiceMessageRecordingTime = recorder.duration
        composeState = composeState.copy(preview: .voicePreview(recordingFileName: fileName, duration: max(1, Int(recorder.duration.rounded()))))
        Task {
            do {
                try await finalization.value
                guard audioRecorder === recorder, recorder.owner == voiceRecordingOwner, composeState.voiceMessageRecordingFileName == fileName, !recorder.cancelled else { return }
                finishingVoiceFileName = nil
                if recorder.duration < VoiceRecordingInteraction.minimumRecordingDuration {
                    discardVoiceMessageRecording()
                    return
                }
                voiceMessageRecordingTime = recorder.duration
                voiceInteraction.finish()
                updateComposeVMRFinished()
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                if !voiceRecordingViewVisible {
                    if saveLastDraft,
                       chatModel.draftChatId == draftChatId(chat.id, chat.chatInfo.groupChatScope()),
                       chatModel.draft?.voiceMessageRecordingFileName == fileName {
                        saveCurrentDraft()
                    }
                    recorder.stop()
                    audioRecorder = nil
                } else if !recorder.canResume {
                    recorder.stop()
                    audioRecorder = nil
                }
                if sendOnFinish && voiceRecordingViewVisible && scenePhase == .active && chatModel.chatId == chat.chatInfo.id {
                    sendMessage(ttl: nil)
                }
            } catch {
                guard audioRecorder === recorder, recorder.owner == voiceRecordingOwner, composeState.voiceMessageRecordingFileName == fileName, !recorder.cancelled else { return }
                finishingVoiceFileName = nil
                voiceInteraction.finishFailed()
                AlertManager.shared.showAlert(Alert(
                    title: Text("Unable to prepare voice message"),
                    message: Text(error.localizedDescription),
                    primaryButton: .default(Text("Try again")) { finishVoiceMessageRecording() },
                    secondaryButton: .destructive(Text("Delete recording")) { discardVoiceMessageRecording() }
                ))
            }
        }
    }

    private func resumeVoiceMessageRecording() {
        guard voiceRecordingViewVisible, scenePhase == .active, let recorder = audioRecorder,
              composeState.voiceMessageRecordingState == .finished,
              composeState.voiceMaskingState == .available else { return }
        stopPlayback.toggle()
        chatModel.stopPreviousRecPlay = composeState.voiceMessageRecordingFileName.map(getAppFilePath)
        // Stop preview playback before restoring the recording audio session.
        DispatchQueue.main.async {
            guard voiceRecordingViewVisible, scenePhase == .active, audioRecorder === recorder, composeState.voiceMessageRecordingState == .finished else { return }
            if recorder.resume() {
                voiceInteraction.resume()
                composeState = composeState.copy(voiceMessageRecordingState: .recording)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            } else {
                AlertManager.shared.showAlertMsg(title: "Unable to resume recording", message: "Your recording is still available to listen to or send.")
            }
        }
    }

    private func applyVoiceMask(_ preset: XauXatVoiceMaskPreset, rememberSelection: Bool) {
        prepareVoiceEffects(preset, ambience: voiceNoteAmbience) {
            if rememberSelection { voiceNotePreset = preset }
        }
    }

    private func prepareVoiceEffects(_ preset: XauXatVoiceMaskPreset, ambience: XauXatCallAmbience, onSuccess: @escaping () -> Void) {
        let previousState = composeState.voiceMaskingState
        guard previousState == .available,
              case let .voicePreview(fileName, duration) = composeState.preview else { return }
        let userID = chatModel.currentUser?.userId
        let scope = xauXatStorageScope()

        stopPlayback.toggle()
        audioRecorder?.stop()
        audioRecorder = nil
        composeState = composeState.copy(voiceMaskingState: .processing)
        let recordingURL = getAppFilePath(fileName)

        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try XauXatVoiceMask.apply(to: recordingURL, preset: preset, ambience: ambience, declaredDuration: TimeInterval(duration))
                }.value
                guard completeProcessing(.applied(preset)) else { return }
                if voiceRecordingViewVisible && scenePhase == .active && chatModel.chatId == chat.chatInfo.id {
                    onSuccess()
                }
            } catch {
                if completeProcessing(previousState) && voiceRecordingViewVisible {
                    AlertManager.shared.showAlertMsg(
                        title: "Unable to apply voice effects",
                        message: "Nothing was sent. \(error.localizedDescription)"
                    )
                }
            }
        }

        func completeProcessing(_ state: VoiceMaskingState) -> Bool {
            guard chatModel.currentUser?.userId == userID, xauXatStorageScope() == scope else { return false }
            if chatModel.draftChatId == draftChatId(chat.id, chat.chatInfo.groupChatScope()),
               let draft = chatModel.draft, draft.voiceMessageRecordingFileName == fileName {
                chatModel.draft = draft.copy(voiceMaskingState: state)
            }
            guard composeState.voiceMessageRecordingFileName == fileName else { return false }
            composeState = composeState.copy(voiceMaskingState: state)
            return true
        }
    }

    // Spec: spec/client/compose.md#allowVoiceMessagesToContact
    private func allowVoiceMessagesToContact() {
        if case let .direct(contact) = chat.chatInfo {
            allowFeatureToContact(contact, .voice)
        }
    }

    // ? maybe we shouldn't have duration in ComposePreview.voicePreview
    private func updateComposeVMRFinished() {
        var preview = composeState.preview
        if let recordingFileName = composeState.voiceMessageRecordingFileName,
           let recordingTime = voiceMessageRecordingTime {
            preview = .voicePreview(recordingFileName: recordingFileName, duration: max(1, Int(recordingTime.rounded())))
        }
        composeState = composeState.copy(
            preview: preview,
            voiceMessageRecordingState: .finished
        )
    }

    private func cancelCurrentVoiceRecording() {
        if let recorder = audioRecorder, recorder.owner != voiceRecordingOwner {
            audioRecorder = nil
            voiceInteraction.reset()
            finishingVoiceFileName = nil
            return
        }
        finishingVoiceFileName = nil
        voiceInteraction.reset()
        audioRecorder?.stop()
        audioRecorder = nil
        if let fileName = composeState.voiceMessageRecordingFileName {
            cancelVoiceMessageRecording(fileName)
        }
    }

    // Spec: spec/client/compose.md#cancelVoiceMessageRecording
    private func cancelVoiceMessageRecording(_ fileName: String) {
        finishingVoiceFileName = nil
        voiceInteraction.reset()
        stopPlayback.toggle()
        audioRecorder?.stop()
        audioRecorder = nil
        removeFile(fileName)
    }

    // Spec: spec/client/compose.md#clearState
    private func clearState(live: Bool = false) {
        voiceSendOnFinish = false
        finishingVoiceFileName = nil
        voiceInteraction.reset()
        audioRecorder?.stop()
        if live {
            composeState.inProgress = false
        } else {
            composeState = ComposeState()
            resetLinkPreview()
        }
        chosenMedia = []
        codeLockCode = nil
        codeLockMaxAttempts = nil
        codeLockDestroyOnExhaustion = false
        audioRecorder = nil
        voiceMessageRecordingTime = nil
        voiceRecordingLevels = []
    }

    // Spec: spec/client/compose.md#saveCurrentDraft
    private func saveCurrentDraft() {
        chatModel.draft = composeState
        chatModel.draftChatId = draftChatId(chat.id, chat.chatInfo.groupChatScope())
    }

    // Spec: spec/client/compose.md#clearCurrentDraft
    private func clearCurrentDraft(for submittedChatId: String? = nil) {
        if chatModel.draftChatId == (submittedChatId ?? draftChatId(chat.id, chat.chatInfo.groupChatScope())) {
            chatModel.draft = nil
            chatModel.draftChatId = nil
        }
    }

    // Spec: spec/client/compose.md#showLinkPreview
    private func showLinkPreview(_ parsedMsg: [FormattedText]?) {
        prevLinkUrl = linkUrl
        (linkUrl, hasSimplexLink) = getMessageLinks(parsedMsg)
        if let url = linkUrl {
            if url != composeState.linkPreview?.uri && url != pendingLinkUrl {
                pendingLinkUrl = url
                if prevLinkUrl == url {
                    loadLinkPreview(url)
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        loadLinkPreview(url)
                    }
                }
            }
        } else {
            composeState = composeState.copy(preview: .noPreview)
        }
    }

    // Spec: spec/client/compose.md#getMessageLinks
    private func getMessageLinks(_ parsedMsg: [FormattedText]?) -> (url: String?, hasSimplexLink: Bool) {
        guard let parsedMsg else { return (nil, false) }
        let simplexLink = parsedMsgHasSimplexLink(parsedMsg)
        for ft in parsedMsg {
            if let link = ft.linkUri, !cancelledLinks.contains(link) && !isSimplexLink(link) {
                return (link, simplexLink)
            }
        }
        return (nil, simplexLink)
    }

    private func isSimplexLink(_ link: String) -> Bool {
        link.starts(with: "https://simplex.chat") || link.starts(with: "http://simplex.chat") || link.starts(with: "simplex:/")
    }

    private func cancelLinkPreview() {
        if let pendingLink = pendingLinkUrl {
            cancelledLinks.insert(pendingLink)
        }
        if let uri = composeState.linkPreview?.uri {
            cancelledLinks.insert(uri)
        }
        pendingLinkUrl = nil
        composeState = composeState.copy(preview: .noPreview)
    }

    // Spec: spec/client/compose.md#loadLinkPreview
    private func loadLinkPreview(_ urlStr: String) {
        if pendingLinkUrl == urlStr, let url = URL(string: urlStr) {
            if linkPreviewsShowAlert {
                showLinkPreviewsConfirmAlert { enable in
                    if let enable {
                        useLinkPreviews = enable
                        linkPreviewsShowAlert = false
                        UserDefaults.standard.set(enable, forKey: DEFAULT_PRIVACY_LINK_PREVIEWS)
                        if enable {
                            fetchLinkPreview(url, urlStr: urlStr)
                        } else {
                            pendingLinkUrl = nil
                            composeState = composeState.copy(preview: .noPreview)
                        }
                    } else {
                        cancelLinkPreview()
                    }
                }
                return
            }
            fetchLinkPreview(url, urlStr: urlStr)
        }
    }

    private func fetchLinkPreview(_ url: URL, urlStr: String) {
        composeState = composeState.copy(preview: .linkPreview(linkPreview: nil))
        getLinkPreview(url: url) { linkPreview in
            if let linkPreview, pendingLinkUrl == urlStr, useLinkPreviews, !linkPreviewsShowAlert {
                composeState = composeState.copy(preview: .linkPreview(linkPreview: linkPreview))
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    composeState = composeState.copy(preview: .noPreview)
                }
            }
            pendingLinkUrl = nil
        }
    }

    private func showLinkPreviewsConfirmAlert(onChoice: @escaping (Bool?) -> Void) {
        showAlert(
            NSLocalizedString("Enable link previews?", comment: "alert title"),
            message: NSLocalizedString("Creating a preview can contact the website outside Tor and reveal your IP address before you send a message.", comment: "alert message"),
            actions: {
                [
                    UIAlertAction(title: NSLocalizedString("Disable", comment: "alert button"), style: .destructive) { _ in onChoice(false) },
                    UIAlertAction(title: NSLocalizedString("Enable", comment: "alert button"), style: .default) { _ in onChoice(true) }
                ]
            }
        )
    }

    private func resetLinkPreview() {
        linkUrl = nil
        prevLinkUrl = nil
        pendingLinkUrl = nil
        cancelledLinks = []
    }
}

private struct XauXatCodeLockSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var confirmation = ""
    @State private var maxAttempts: Int? = 5
    @State private var destroyOnExhaustion = false
    @State private var validationMessage: String?

    let onSave: (String, Int?, Bool) -> Void

    var body: some View {
        NavigationView {
            XauXatSettingsList(isForm: true) {
                Section {
                    SecureField("Code", text: $code)
                        .textContentType(.newPassword)
                        .privacySensitive()
                    SecureField("Confirm code", text: $confirmation)
                        .textContentType(.newPassword)
                        .privacySensitive()
                } header: {
                    Text("Protect content")
                } footer: {
                    Text("Share this code through a different secure channel. XauXat does not send or save it.")
                }

                Section {
                    Picker("Maximum attempts", selection: $maxAttempts) {
                        Text("3 attempts").tag(Optional(3))
                        Text("5 attempts").tag(Optional(5))
                        Text("10 attempts").tag(Optional(10))
                        Text("Unlimited").tag(nil as Int?)
                    }
                    Toggle("Destroy after final failed attempt", isOn: $destroyOnExhaustion)
                        .disabled(maxAttempts == nil)
                        .onChange(of: maxAttempts) { limit in
                            if limit == nil { destroyOnExhaustion = false }
                        }
                } footer: {
                    Text(destroyOnExhaustion
                        ? "After the final failed attempt, the recipient's device permanently loses access to the content."
                        : "Failed attempts are stored securely on the recipient's device and survive app restarts.")
                }

                if let validationMessage {
                    Text(validationMessage)
                        .foregroundColor(.red)
                }
            }
            .navigationTitle("Content code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Protect") { save() }
                        .disabled(code.isEmpty || confirmation.isEmpty)
                }
            }
        }
        .interactiveDismissDisabled(!code.isEmpty || !confirmation.isEmpty)
        .modifier(XauXatAppSwitcherProtection())
    }

    private func save() {
        guard code == confirmation else {
            validationMessage = NSLocalizedString("Codes do not match.", comment: "code-lock validation")
            return
        }
        guard code.utf8.count >= 4, code.utf8.count <= 128 else {
            validationMessage = NSLocalizedString("Use a code between 4 and 128 characters.", comment: "code-lock validation")
            return
        }
        guard maxAttempts.map(XauXatCodeLockedEnvelope.allowedAttemptLimits.contains) ?? true else {
            validationMessage = NSLocalizedString("Choose a limit between 1 and 20 attempts.", comment: "code-lock attempt validation")
            return
        }
        guard !destroyOnExhaustion || maxAttempts != nil else {
            validationMessage = NSLocalizedString("Choose a finite attempt limit to enable destruction.", comment: "code-lock destruction validation")
            return
        }
        onSave(code, maxAttempts, destroyOnExhaustion)
        code = ""
        confirmation = ""
        dismiss()
    }
}

func sanitizeMessage(_ parsedMsg: [FormattedText]) -> (message: String, parsedMsg: [FormattedText], sanitizedPos: Int?) {
    var pos: Int = 0
    var updatedMsg = ""
    var sanitizedPos: Int? = nil
    let updatedParsedMsg = parsedMsg.map { ft in
        var updated = ft
        switch ft.format {
        case .uri:
            if let sanitized = parseSanitizeUri(ft.text, safe: true)?.uriInfo?.sanitized {
                updated = FormattedText(text: sanitized, format: .uri)
                pos += updated.text.count
                sanitizedPos = pos
            }
        case let .hyperLink(text, uri):
            if let sanitized = parseSanitizeUri(uri, safe: true)?.uriInfo?.sanitized {
                let updatedText = if let text { "[\(text)](\(sanitized))" } else { sanitized }
                updated = FormattedText(text: updatedText, format: .hyperLink(showText: text, linkUri: sanitized))
                pos += updated.text.count
                sanitizedPos = pos
            }
        default:
            pos += ft.text.count
        }
        updatedMsg += updated.text
        return updated
    }
    return (message: updatedMsg, parsedMsg: updatedParsedMsg, sanitizedPos: sanitizedPos)
}
