#!/usr/bin/env python3
"""Exercise the actual photo handoff, preparation and command policy with a held native reply."""
import os
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2] / "apps/ios/Shared"
compose = (root / "Views/Chat/ComposeMessage/ComposeView.swift").read_text(encoding="utf-8")
api = (root / "Model/SimpleXAPI.swift").read_text(encoding="utf-8")


def section(source, start, end):
    first = source.index(start)
    return source[first:source.index(end, first)]


source = r"""
import Foundation

typealias ChatId = String
typealias UIImage = String
enum ChatType { case direct, group }
enum XauXatStorageScope { case primary, decoy }
enum Mode { case normal, oneTime, pressToView }
enum UploadContent { case simpleImage(String), animatedImage(String), video }
enum Preview { case noPreview, mediaPreviews([(String, UploadContent?)]) }
struct Item: Equatable { let id: Int64 }
enum Context: Equatable { case noContextItem, quotedItem(Item) }
struct ComposeState {
    var message = ""
    var preview = Preview.noPreview
    var contextItem = Context.noContextItem
    var editing = false, forwarding = false, reporting = false, inProgress = false
    var liveMessage: Int?
    var photoSendMode = Mode.pressToView
    var allowOneTimePhotoSave = false
    var empty: Bool { noPreview && message.isEmpty }
    var noPreview: Bool { if case .noPreview = preview { return true }; return false }
}
struct CryptoFile { let filePath: String }
struct Prepared { let file: CryptoFile; let privacy: Bool }
enum MsgContent { case image(text: String, image: String), xauXatImage(text: String, image: String, privacy: Bool), voice, text }
struct ComposedMessage {
    let fileSource: CryptoFile?
    let quotedItemId: Int64?
    let msgContent: MsgContent
}
var removed: [String] = []
func removeFile(_ path: String) { removed.append(path) }
func saveImage(_ img: UIImage) -> CryptoFile? { img.isEmpty ? nil : CryptoFile(filePath: img) }
func saveAnimImage(_ img: UIImage) -> CryptoFile? { saveImage(img) }
func saveXauXatOneTimeImage(_ img: UIImage, allowSave: Bool, pressToView: Bool) -> Prepared? {
    precondition(!pressToView || !allowSave)
    return saveImage(img).map { Prepared(file: $0, privacy: pressToView) }
}
func saveXauXatOneTimeAnimImage(_ img: UIImage, allowSave: Bool, pressToView: Bool) -> Prepared? {
    saveXauXatOneTimeImage(img, allowSave: allowSave, pressToView: pressToView)
}
var store = XauXatStorageScope.primary
func xauXatStorageScope() -> XauXatStorageScope { store }
let DEFAULT_PRIVACY_SAVE_LAST_DRAFT = "fixture-\(UUID())"
struct Info { let apiId: Int64 = 7; var chatType = ChatType.direct; var sendMsgEnabled = true }
struct Chat { let chatInfo = Info(); let id = "@7" }
struct User { var userId: Int64 = 1 }
struct AlertManager {
    static let shared = AlertManager()
    func showAlertMsg(title: String, message: String) {}
}
final class Rejection {
    var count = 0
    var handler: ((PhotoDestination, ComposeState) -> Void)?
    func send(_ value: (PhotoDestination, ComposeState)) { count += 1; handler?(value.0, value.1) }
}
final class ChatModel {
    var chatId: String? = "@7"
    var currentUser: User? = User()
    var pendingPhotos: [UUID: PhotoDestination] = [:]
    var draftRevision = 0
    var draft: ComposeState? { didSet { draftRevision += 1 } }
    var draftChatId: String?
    var rejectedPhoto = Rejection()
    var accepted: [Item] = []
    func getChat(_ id: String) -> Chat? { id == "@7" ? Chat() : nil }
    func addChatItem(_ info: Info, _ item: Item) { accepted.append(item) }
}
@MainActor var calls = 0
@MainActor var reply: CheckedContinuation<[Item]?, Never>?
@MainActor func apiSendMessages(type: ChatType, id: Int64, scope: Int?, ttl: Int?, sign: Bool,
                                composedMessages: [ComposedMessage]) async -> [Item]? {
    precondition(type == .direct && id == 7 && ttl == 30 && sign)
    precondition(composedMessages.count == 2 && composedMessages[0].quotedItemId == nil)
    precondition(composedMessages[1].quotedItemId == 42)
    guard case .xauXatImage("caption", _, true) = composedMessages[1].msgContent else { fatalError() }
    precondition(watchDirectCommand(type: type, live: false, messages: composedMessages))
    calls += 1
    return await withCheckedContinuation { reply = $0 }
}
// implementation
@MainActor final class Composer {
    let chatModel: ChatModel
    let chat = Chat()
    var composeState = ComposeState()
    let chosenMedia = [UploadContent]()
    let codeLockCode: String? = nil
    let voiceInteraction = (active: false, ready: false)
    let expressionSending = false
    init(_ model: ChatModel) { chatModel = model }
    func clearState() { composeState = ComposeState() }
    func clearCurrentDraft() { chatModel.draft = nil; chatModel.draftChatId = nil }
    // destination
    func tap(ttl: Int?, sign: Bool) {
        // submit
        fatalError("Unexpected second send or fallback to text")
    }
    func receive(_ rejection: (PhotoDestination, ComposeState)) {
        // reject
    }
}
@main struct Tests {
    @MainActor static func wait(_ ready: () -> Bool) async {
        for _ in 0..<5000 {
            if ready() { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        fatalError("Timed out")
    }
    @MainActor static func main() async {
        let target = PhotoDestination(chatId: "@7", userId: 1, store: .primary)
        let file = CryptoFile(filePath: "test")
        let plain = ComposedMessage(fileSource: file, quotedItemId: nil, msgContent: .image(text: "", image: ""))
        let voice = ComposedMessage(fileSource: file, quotedItemId: nil, msgContent: .voice)
        let text = ComposedMessage(fileSource: nil, quotedItemId: nil, msgContent: .text)
        precondition(watchDirectCommand(type: .direct, live: false, messages: [plain]))
        precondition(watchDirectCommand(type: .direct, live: false, messages: [text]))
        precondition(!watchDirectCommand(type: .direct, live: false, messages: [voice]))
        precondition(!watchDirectCommand(type: .direct, live: true, messages: [plain]))
        precondition(!watchDirectCommand(type: .group, live: false, messages: [plain]))
        let media: [(String, UploadContent?)] = [("a", .simpleImage("first")), ("b", .animatedImage("second"))]
        let draft = ComposeState(message: "caption", preview: .mediaPreviews(media), contextItem: .quotedItem(Item(id: 42)), allowOneTimePhotoSave: true)
        precondition(draft.newPhotos?.count == 2 && !draft.canRestorePhoto)
        precondition(ComposeState().canRestorePhoto && !ComposeState(message: "new").canRestorePhoto)
        precondition(ComposeState(preview: .mediaPreviews([("", .video)])).newPhotos == nil)
        // Nobody can open a one-time photo from its sender's own vault.
        for mode: Mode in [.normal, .oneTime, .pressToView] {
            var photo = draft
            photo.photoSendMode = mode
            for entry in media {
                guard case .image("kept", _)? = photo.preparePhoto(entry, text: "kept", inVault: true)?.1 else { fatalError() }
            }
        }
        defer { UserDefaults.standard.removeObject(forKey: DEFAULT_PRIVACY_SAVE_LAST_DRAFT) }
        for scenario in 0...5 {
            let model = ChatModel()
            UserDefaults.standard.set(scenario != 4, forKey: DEFAULT_PRIVACY_SAVE_LAST_DRAFT)
            let previous = calls
            removed = []
            reply = nil
            let original = Composer(model)
            original.composeState = draft
            original.tap(ttl: 30, sign: true)
            original.tap(ttl: 30, sign: true)
            precondition(original.composeState.canRestorePhoto)
            model.chatId = nil
            let reopened = Composer(model)
            model.rejectedPhoto.handler = { reopened.receive(($0, $1)) }
            model.chatId = "@7"
            if scenario == 0 || scenario == 2 { reopened.composeState.message = "new" }
            precondition(model.pendingPhotos.values.contains(target))
            await wait { reply != nil }
            precondition(model.accepted.isEmpty && model.pendingPhotos.count == 1)
            if scenario == 2 { model.draft = ComposeState(message: "new") }
            if scenario == 3 { model.currentUser = User(userId: 2) }
            if scenario == 5 { store = .decoy }
            reply!.resume(returning: scenario == 0 ? [Item(id: 8), Item(id: 9)] : nil)
            await wait { model.pendingPhotos.isEmpty }
            precondition(calls == previous + 1)
            if scenario == 0 || scenario == 2 {
                precondition(reopened.composeState.message == "new")
            } else if scenario == 1 || scenario == 4 {
                precondition(reopened.composeState.newPhotos?.count == 2 && reopened.composeState.message == "caption")
            }
            switch scenario {
            case 0: precondition(model.accepted.count == 2 && model.draft == nil && removed.isEmpty)
            case 1: precondition(model.draft?.message == "caption" && model.draft?.photoSendMode == .pressToView &&
                                 model.draftChatId == "@7" && model.rejectedPhoto.count == 1 && removed == ["first", "second"])
            case 2: precondition(model.draft?.message == "new")
            case 4: precondition(model.draft == nil && model.rejectedPhoto.count == 1)
            case 3: precondition(model.draft == nil && model.rejectedPhoto.count == 0 && removed.count == 2)
            default: precondition(model.draft == nil && model.rejectedPhoto.count == 0 && removed.isEmpty)
            }
            store = .primary
        }
        let failed = ChatModel()
        let previous = calls
        removed = []
        failed.submitPhotos(draft, media: [media[0], ("b", .simpleImage(""))], to: target, ttl: 30, sign: true)
        await wait { failed.pendingPhotos.isEmpty }
        precondition(removed == ["first"] && calls == previous && failed.rejectedPhoto.count == 1)
        print("Photo command, preparation, navigation and rejection checks passed")
    }
}
"""
policy = section(api, "private func watchDirectCommand(", "func apiSendMessages(")
handoff = section(compose, "struct PhotoDestination:", "private func saveXauXatCodeLockedPhoto(")
handoff = handoff.replace(r'logger.info("Attachment prepared in \(elapsed, privacy: .public) ms")', "_ = elapsed")
assert "watchDirectSend: watchDirectCommand(" in api
source = source.replace("// destination", section(compose, "    private var photoDestination:", "    // Spec:"))
source = source.replace("// submit", section(compose, "        // Hand off the snapshot", '        logger.debug("ChatView sendMessage")'))
source = source.replace("// reject", section(compose, "            let (destination, draft) = rejection", "\n        }"))
with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / "Photo.swift"
    path.write_text(source.replace("// implementation", policy + handoff), encoding="utf-8")
    binary = path.with_suffix(".exe" if os.name == "nt" else "")
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", str(path), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True, timeout=30)
