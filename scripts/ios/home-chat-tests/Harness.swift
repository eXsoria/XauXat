import SwiftUI

// Native core and account services are adapters. The destination, swipe gesture,
// row, options sheet, confirmations and error presentation are production views.
typealias ChatId = String
enum ContactStatus { case active, deleted, deletedByUser }
struct Contact {
    var contactStatus: ContactStatus
    var contactId: Int64 = 7
    var active: Bool { contactStatus == .active }
    var isContactCard = false
    var chatDeleted = false
}
struct TestGroup {
    let id: String
    var isChannel = false
    var isSharedVault = false
}
enum ChatInfo {
    case direct(contact: Contact), group(TestGroup, String?), local, contactConnection
    var id: String {
        if case let .group(info, _) = self { return info.id }
        return contact.map { "@\($0.contactId)" } ?? "*7"
    }
    var apiId: Int64 { contact?.contactId ?? 7 }
    enum ChatType { case direct, local, group }
    var chatType: ChatType {
        if case .local = self { return .local }
        return contact == nil ? .group : .direct
    }
    var contact: Contact? {
        if case let .direct(contact) = self { return contact }
        return nil
    }
    var chatViewName: String {
        if case let .group(info, _) = self { return info.isChannel ? "Test channel" : "Test group" }
        return "Test contact"
    }
    var chatDeleted: Bool { contact?.chatDeleted ?? false }
    var contactCard: Bool { false }
    var shortDescr: String? { nil }
    var chatTs: Date { Date(timeIntervalSince1970: 1_800_000_000) }
    var nextNtfMode: NtfMode? { nil }
    var hasMentions: Bool { false }
    var isChannel: Bool { false }
    var isSharedVault: Bool {
        if case let .group(info, _) = self { return info.isSharedVault }
        return false
    }
}
struct NtfMode {
    var icon: String { "bell" }
    func text(mentions: Bool) -> String { "Notifications" }
}
struct ChatItem {
    struct Meta { var itemTs: Date }
    var meta = Meta(itemTs: Date(timeIntervalSince1970: 1_800_000_000))
    func text(isChannel: Bool) -> String { "deleted contact" }
    func xauXatPreviewText(isChannel: Bool) -> String { text(isChannel: isChannel) }
}
struct ChatStats { var unreadCount = 0 }
final class Chat: ObservableObject, Identifiable {
    var id: String { chatInfo.id }
    var viewId: String { id }
    @Published var chatInfo: ChatInfo
    @Published var chatItems = [ChatItem()]
    var chatStats = ChatStats()
    init(chatInfo: ChatInfo, chatItems: [ChatItem] = [ChatItem()]) {
        self.chatInfo = chatInfo
        self.chatItems = chatItems
    }
}
enum ChatDeleteMode { case full(notify: Bool), entity, messages }
final class ChatModel: ObservableObject {
    static let shared = ChatModel()
    var chatRunning: Bool? = true
    var localChatReady = true
    var deletedChats = Set<String>()
    @Published var chats: [Chat] = []
    @Published var result = "No deletion"
    @Published var opens = 0
    struct User { var userId: Int64 }
    @Published var userID: Int64 = 1
    var currentUser: User? { User(userId: userID) }
    var vaultPINRequest: String?
    struct TestLock {
        enum Method { case faceID, separatePIN }
        let lock = Method.separatePIN
        let valid = true
    }
    func vaultLockRecord(for id: String) -> TestLock? { nil }
    func requestVaultPIN(_ id: String, authorized: @escaping () -> Void) {
        fatalError("Vault challenge on a contact or group")
    }
    var laRequest: LocalAuthRequest? {
        didSet {
            guard let request = laRequest else { return }
            precondition(!request.isAppUnlock && !request.selfDestruct && request.isDeletion)
            precondition(request.password == "123456")
            prompts += 1
            if ProcessInfo.processInfo.arguments.contains("manual-pin") {
                pendingPIN = { [weak self] in
                    self?.laRequest = nil
                    request.completed(.success)
                }
            } else {
                laRequest = nil
                request.completed(.success)
            }
        }
    }
    @Published var pendingPIN: (() -> Void)?
    @Published var prompts = 0
    var failOnce = false
    var archiveRequests = 0
    var clearCalls = 0
    var deleteCalls = 0
    func getChat(_ id: String) -> Chat? { chats.first { $0.id == id } }
    func removeChat(_ id: String) { chats.removeAll { $0.id == id } }
    func addChat(_ chat: Chat) { chats.append(chat) }
}
enum XauXatStorageScope { case primary, decoy }
func xauXatStorageScope() -> XauXatStorageScope { .primary }
enum SceneDelegate { static let windowStatic: UIWindow? = nil }
func dismissAllSheets(animated: Bool, completion: () -> Void) { completion() }
struct FixtureKey {
    let password: String
    func get() -> String? { password }
}
let kcAppPassword = FixtureKey(password: "123456")
let kcDecoyPassword = FixtureKey(password: "987654")
struct XauXatPINAttemptStore {
    static let shared = XauXatPINAttemptStore()
    let lockRemaining: TimeInterval? = nil
    func status() -> Self { self }
}
extension XauXatDeleteOwner {
    @MainActor
    func clear(_ chat: Chat) async -> Alert? {
        await clearChat(chat)
        return nil
    }
}
struct HiddenGroupAccess {
    static var usesAppPIN: Bool { ProcessInfo.processInfo.arguments.contains("linked-archive") }
    static func openLinkedArchive(_ authorized: @escaping (Self) -> Void) {
        if usesAppPIN { authorized(Self()) }
    }
    var current: Bool { true }
    static func search(_ query: String) async -> Self? { !usesAppPIN && query == "012345" ? Self() : nil }
    func contains(_ id: String) -> Bool { id == "#8" }
}
final class ItemsModel {
    func openHiddenGroup(_ chat: Chat, access: HiddenGroupAccess) { loadOpenChat(chat.id) }
    static let shared = ItemsModel()
    func loadOpenChat(_ id: String) { ChatModel.shared.opens += 1 }
}
final class XauXatPlusEntitlements: ObservableObject {
    enum Feature { case conversationLock, hiddenChats }
    func isAuthorized(for feature: Feature) -> Bool { true }
}
struct XauXatPlusView: View { var body: some View { Text("Plus") } }
struct SomeAlert: Identifiable { var alert: Alert; var id: String }
final class AlertManager {
    static let shared = AlertManager()
    func showAlert(_ alert: Alert) {}
    func showAlertMsg(title: LocalizedStringKey, message: LocalizedStringKey? = nil) {}
}
struct SomeSheet<Content: View>: Identifiable {
    @ViewBuilder var content: Content
    var id: String
    var fraction = 0.4
}
struct ChatListNavLink: View {
    var chat: Chat
    @Binding var parentSheet: SomeSheet<AnyView>?
    var body: some View {
        Text("Legacy row").accessibilityIdentifier("legacy.row")
            .swipeActions { Button("Legacy delete") {} }
    }
}
struct ChatInfoImage: View {
    var chat: Chat
    var size: CGFloat
    var color: Color
    var radiusOverride: CGFloat?
    var body: some View {
        Image(systemName: "person.circle.fill").resizable()
            .frame(width: size, height: size).foregroundColor(color)
    }
}
func formatTimestampText(_ date: Date) -> Text { Text("16:18") }
func chatPreviewText(_ chat: Chat) -> String {
    if case let .direct(contact) = chat.chatInfo, !contact.active { return "deleted contact" }
    return "Message preview"
}
func xauXatIsChatLocked(_ id: String) -> Bool { false }
func xauXatReadHiddenChats() throws -> Set<String> { ["#8"] }
func xauXatIsChatHidden(_ id: String) -> Bool { id == "#8" }
func reconnectAllServers() async throws {}
enum ConversationAccess {
    enum Action { case setup, remove, hide }
    static func present(_ action: Action, chatID: String) {
        if action == .hide {
            ChatModel.shared.archiveRequests += 1
            ChatModel.shared.result = "Archive request \(ChatModel.shared.archiveRequests) for " + chatID
        }
    }
}
func toggleNotifications(_ chat: Chat, enableNtfs: NtfMode) {}
func authenticate(title: String, reason: String, completion: (Result<Void, Error>) -> Void) {
    completion(.success(()))
}
extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

struct FixtureLog { func error(_ message: String) {} }
let logger = FixtureLog()
func responseError(_ error: Error) -> String { error.localizedDescription }
func xauXatConnectionErrorMessage(_ error: Error) async -> String { responseError(error) }
func mkAlert(title: LocalizedStringKey, message: LocalizedStringKey) -> Alert {
    Alert(title: Text(title), message: Text(message))
}
@MainActor
func apiDeleteContact(id: Int64, chatDeleteMode: ChatDeleteMode) async throws -> Contact {
    let m = ChatModel.shared
    m.deleteCalls += 1
    if m.failOnce {
        m.failOnce = false
        throw NSError(domain: "fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Local store unavailable"])
    }
    guard let contact = m.chats.compactMap({ $0.chatInfo.contact }).first(where: { $0.contactId == id }) else {
        throw NSError(domain: "fixture", code: 2)
    }
    switch chatDeleteMode {
    case let .full(notify):
        m.result = "Full deletion notify=\(notify)"
        UserDefaults.standard.set(true, forKey: "fixture.deleted")
    case .messages:
        m.result = "Messages deleted; contact retained"
    case .entity:
        m.result = "Contact entity removed"
    }
    return contact
}

@MainActor
func clearChat(_ chat: Chat) async {
    chat.chatItems.removeAll()
    ChatModel.shared.clearCalls += 1
    ChatModel.shared.result = "Cleared \(chat.id) \(ChatModel.shared.clearCalls) time(s)"
}

@main struct HomeChatHarness: App {
    @StateObject private var model = ChatModel.shared
    @StateObject private var entitlements = XauXatPlusEntitlements()
    @State private var parentSheet: SomeSheet<AnyView>?
    @State private var showNewChatSheet = false
    @StateObject private var deletion = XauXatDeletion()

    init() {
        let args = ProcessInfo.processInfo.arguments
        let status: ContactStatus = args.contains("deleted-by-user") ? .deletedByUser
            : args.contains("active") ? .active : .deleted
        if !args.contains("preserve-store") {
            UserDefaults.standard.removeObject(forKey: "fixture.deleted")
        }
        let contact = Chat(chatInfo: .direct(contact: Contact(contactStatus: status)))
        if args.contains("named-vault") {
            ChatModel.shared.chats = [Chat(chatInfo: .local)]
        } else if args.contains("archived-contact") {
            let archived = Contact(contactStatus: .active, contactId: 8, chatDeleted: true)
            ChatModel.shared.chats = [contact, Chat(chatInfo: .direct(contact: archived))]
        } else if args.contains("many-chats") {
            ChatModel.shared.chats = (1...40).map {
                Chat(chatInfo: .direct(contact: Contact(contactStatus: .active, contactId: Int64($0))))
            }
        } else if args.contains("groups-only") || args.contains("mixed-chats") {
            ChatModel.shared.chats = [
                contact, Chat(chatInfo: .local),
                Chat(chatInfo: .group(TestGroup(id: "#7"), nil)),
                Chat(chatInfo: .group(TestGroup(id: "#8"), nil)),
                Chat(chatInfo: .group(TestGroup(id: "#9", isChannel: true), nil)),
                Chat(chatInfo: .group(TestGroup(id: "#10"), "reports")),
                Chat(chatInfo: .group(TestGroup(id: "#11", isSharedVault: true), nil))
            ]
        } else if args.contains("group-and-contact") {
            ChatModel.shared.chats = [Chat(chatInfo: .group(TestGroup(id: "#7"), nil)), contact]
            if args.contains("second-contact") {
                ChatModel.shared.chats.append(Chat(chatInfo: .direct(contact: Contact(contactStatus: status, contactId: 8))))
            }
        } else {
            ChatModel.shared.chats = UserDefaults.standard.bool(forKey: "fixture.deleted") ? [] : [contact]
        }
        ChatModel.shared.failOnce = args.contains("fail-once")
        ChatModel.shared.result = "No deletion"
        ChatModel.shared.opens = 0
    }

    private var relayNotice: XauXatRelayNotice.Level? {
        let args = ProcessInfo.processInfo.arguments
        return args.contains("relays-unstable") ? .unstable : args.contains("relays-connecting") ? .connecting : nil
    }

    var body: some Scene {
        WindowGroup {
            if ProcessInfo.processInfo.arguments.contains("archive-options") {
                ArchiveOptionsFixture()
            } else if ProcessInfo.processInfo.arguments.contains("tab-navigation") {
                NavigationFixture()
            } else {
                chatFixture
            }
        }
    }

    private var chatFixture: some View {
        VStack {
            if ProcessInfo.processInfo.arguments.contains("named-vault"), let vault = model.chats.first {
                XauXatDeletionBar(deletion: deletion, kind: .vault, visible: [vault],
                                  selectedName: { _ in "Travel docs" })
                XauXatSelectableRow(deletion: deletion, chat: vault, kind: .vault,
                                    selectionLabel: "Travel docs") {
                    Button("Open vault") {}
                }
            } else if ProcessInfo.processInfo.arguments.contains("archived-contact") {
                XauXatDeletionBar(deletion: deletion, kind: .contacts, visible: model.chats)
                ForEach(model.chats, id: \.viewId) { chat in
                    XauXatSelectableRow(deletion: deletion, chat: chat, kind: .contacts) {
                        Button(chat.id) {}
                    }
                }
            } else {
                XauXatChatsView(palette: XauXatPalette(.light), parentSheet: $parentSheet,
                    showNewChatSheet: $showNewChatSheet, relayNotice: relayNotice)
            }
            if ProcessInfo.processInfo.arguments.contains("detail-clear"), let chat = model.chats.first {
                Button("Clear from details") { XauXatDeleteOwner.requestClear(chat) }
            }
            Text(model.result).accessibilityIdentifier("delete.result")
            Text("Opened \(model.opens)").accessibilityIdentifier("open.result")
            if ProcessInfo.processInfo.arguments.contains("manual-pin") {
                Text("Prompts \(model.prompts), deletions \(model.deleteCalls), clears \(model.clearCalls)")
                    .accessibilityIdentifier("pin.count")
                if let authorize = model.pendingPIN {
                    Button("Accept PIN") { model.pendingPIN = nil; authorize() }
                    Button("Cancel PIN") {
                        let request = model.laRequest
                        model.laRequest = nil
                        model.pendingPIN = nil
                        request?.completed(.failed(authError: nil))
                    }
                    Button("Change owner") { model.userID += 1 }
                }
            }
            if ProcessInfo.processInfo.arguments.contains("group-and-contact") {
                Text(model.getChat("@7") == nil ? "Contact removed" : "Contact retained")
                    .accessibilityIdentifier("contact.state")
                Button("Check contact-only API") {
                    guard let group = model.chats.first(where: { $0.chatInfo.contact == nil }) else { return }
                    Task {
                        if await deleteContactChat(group) != nil {
                            model.result = "Rejected group before \(model.deleteCalls) contact requests"
                        }
                    }
                }
            }
            Button("Receive deletion event") {
                model.chats.first?.chatInfo = .direct(contact: Contact(contactStatus: .deleted))
            }
        }
        .background(XauXatPalette(.light).background)
        .environmentObject(model).environmentObject(entitlements)
    }
}

private struct NavigationFixture: View {
    @State private var selection = XauXatTab.chats
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        XauXatBottomNavigation(palette: XauXatPalette(scheme), selection: $selection, unreadCounts: (chats: 5, groups: 2)) { tab in
            ScrollView {
                Text(tab.title).accessibilityIdentifier("page.\(tab.rawValue)")
                ForEach(0..<30) { i in
                    Label("Row \(i)", systemImage: tab.symbol)
                        .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
                        .padding(.horizontal)
                }
            }
            .background(XauXatPalette(scheme).background.ignoresSafeArea())
        }
        .preferredColorScheme(ProcessInfo.processInfo.arguments.contains("dark-bar") ? .dark : .light)
    }
}

private struct ArchiveOptionsFixture: View {
    @State private var result: String?
    private let args = ProcessInfo.processInfo.arguments

    var body: some View {
        if let result {
            Text(result).accessibilityIdentifier("archive.result")
        } else {
            XauXatArchivePINOptions(
                title: "Hidden groups PIN",
                hasAppPIN: !args.contains("no-app-pin"),
                linked: args.contains("linked"),
                useAppPIN: { result = "app" },
                setManually: { result = "manual" },
                close: { result = "close" }
            )
            .preferredColorScheme(args.contains("dark") ? .dark : .light)
        }
    }
}
