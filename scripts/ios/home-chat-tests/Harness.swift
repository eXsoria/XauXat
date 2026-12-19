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
}
struct TestGroup {
    let id: String
    var isChannel = false
}
enum ChatInfo {
    case direct(contact: Contact), group(TestGroup, String?), local, contactConnection
    var id: String {
        if case let .group(info, _) = self { return info.id }
        return contact.map { "@\($0.contactId)" } ?? "*7"
    }
    var apiId: Int64 { contact?.contactId ?? 7 }
    var contact: Contact? {
        if case let .direct(contact) = self { return contact }
        return nil
    }
    var chatViewName: String { contact == nil ? "Test group" : "Test contact" }
    var chatDeleted: Bool { false }
    var contactCard: Bool { false }
    var shortDescr: String? { nil }
    var chatTs: Date { Date(timeIntervalSince1970: 1_800_000_000) }
    var nextNtfMode: NtfMode? { nil }
    var hasMentions: Bool { false }
    var isChannel: Bool { false }
}
struct NtfMode {
    var icon: String { "bell" }
    func text(mentions: Bool) -> String { "Notifications" }
}
struct ChatItem {
    struct Meta { var itemTs: Date }
    var meta = Meta(itemTs: Date(timeIntervalSince1970: 1_800_000_000))
    func text(isChannel: Bool) -> String { "deleted contact" }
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
    var deletedChats = Set<String>()
    @Published var chats: [Chat] = []
    @Published var result = "No deletion"
    @Published var opens = 0
    var failOnce = false
    var clearCalls = 0
    var deleteCalls = 0
    func removeChat(_ id: String) { chats.removeAll { $0.id == id } }
    func addChat(_ chat: Chat) { chats.append(chat) }
}
final class ItemsModel {
    static let shared = ItemsModel()
    func loadOpenChat(_ id: String) { ChatModel.shared.opens += 1 }
}
final class XauXatPlusEntitlements: ObservableObject {
    enum Feature { case conversationLock }
    func isAuthorized(for feature: Feature) -> Bool { true }
}
struct XauXatPlusView: View { var body: some View { Text("Plus") } }
struct SomeAlert: Identifiable { var alert: Alert; var id: String }
final class AlertManager {
    static let shared = AlertManager()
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
func xauXatIsChatHidden(_ id: String) -> Bool { id == "#8" }
func reconnectAllServers() async throws {}
func xauXatSetChatLocked(_ id: String, locked: Bool) -> Bool { true }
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

    init() {
        let args = ProcessInfo.processInfo.arguments
        let status: ContactStatus = args.contains("deleted-by-user") ? .deletedByUser
            : args.contains("active") ? .active : .deleted
        if !args.contains("preserve-store") {
            UserDefaults.standard.removeObject(forKey: "fixture.deleted")
        }
        let contact = Chat(chatInfo: .direct(contact: Contact(contactStatus: status)))
        if args.contains("many-chats") {
            ChatModel.shared.chats = (1...40).map {
                Chat(chatInfo: .direct(contact: Contact(contactStatus: .active, contactId: Int64($0))))
            }
        } else if args.contains("groups-only") {
            ChatModel.shared.chats = [
                contact, Chat(chatInfo: .local),
                Chat(chatInfo: .group(TestGroup(id: "#7"), nil)),
                Chat(chatInfo: .group(TestGroup(id: "#8"), nil)),
                Chat(chatInfo: .group(TestGroup(id: "#9", isChannel: true), nil)),
                Chat(chatInfo: .group(TestGroup(id: "#10"), "reports"))
            ]
        } else if args.contains("group-and-contact") {
            ChatModel.shared.chats = [Chat(chatInfo: .group(TestGroup(id: "#7"), nil)), contact]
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
            VStack {
                XauXatChatsView(palette: XauXatPalette(.light), parentSheet: $parentSheet,
                    showNewChatSheet: $showNewChatSheet, relayNotice: relayNotice,
                    groupsOnly: ProcessInfo.processInfo.arguments.contains("groups-only"))
                Text(model.result).accessibilityIdentifier("delete.result")
                Text("Opened \(model.opens)").accessibilityIdentifier("open.result")
                if ProcessInfo.processInfo.arguments.contains("group-and-contact") {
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
}

