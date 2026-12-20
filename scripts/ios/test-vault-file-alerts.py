"""Exercise the iOS app and NSE vault notification policy with a controlled chat core."""
from pathlib import Path
import subprocess
import sys
import tempfile

ios = Path(__file__).resolve().parents[2] / "apps/ios"
types = (ios / "SimpleXChat/ChatTypes.swift").read_text(encoding="utf-8")
notifications = (ios / "SimpleXChat/Notifications.swift").read_text(encoding="utf-8")
model = (ios / "Shared/Model/ChatModel.swift").read_text(encoding="utf-8")
nse = (ios / "SimpleX NSE/NotificationService.swift").read_text(encoding="utf-8")
app = (ios / "Shared/Model/NtfManager.swift").read_text(encoding="utf-8")
api = (ios / "Shared/Model/SimpleXAPI.swift").read_text(encoding="utf-8")
for path in (app, nse):
    assert "cInfo.ntfsEnabled(chatItem: cItem)" in path
assert "if !cInfo.isSharedVault && cItem.showNotification" in api
assert "targetContentIdentifier: cInfo.isSharedVault ? nil : cInfo.id" in notifications
assert "if chat.chatInfo.isSharedVault || xauXatIsChatHidden(chat.id)" in model
assert "ntf.notificationEvent != nil && !ntf.isVaultMessage" in nse
assert nse.index(r"if ntfs.contains(where: \.isVaultMessage)") < nse.index("= newMsgsChatsNames(ntfs)")


def section(code, start, end):
    first = code.index(start)
    return code[first:code.index(end, first)]


swift = r"""
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
// Only key separation is being tested on platforms without CryptoKit.
enum SHA256 { static func hash(data: Data) -> Data { data } }
#endif
let suite = "vault-alert-tests." + UUID().uuidString
let groupDefaults = UserDefaults(suiteName: suite)!
enum MsgFilter { case all, mentions, none }
struct Settings { var enableNtfs: MsgFilter = .all; var favorite = true; var sendRcpts = false }
struct Member { var memberId = "member"; var memberCurrent = true }
struct GroupInfo {
    var groupId: Int64 = 1
    var id: String { "#\(groupId)" }
    var isSharedVault = true
    var membership = Member()
    var createdAt = Date(timeIntervalSince1970: 100)
    var chatSettings = Settings()
}
""" + section(notifications, "extension GroupInfo {", "let contactHidden") + """
struct Meta { var userMention = false; var itemDeleted: Int? }
enum Direction { case groupRcv(Member), groupSnd }
enum Content { case rcvMsgContent(String), event }
struct ChatItem {
    var isRcvNew = true
    var chatDir = Direction.groupRcv(Member())
    var content = Content.rcvMsgContent("")
    var meta = Meta()
    var file: Int? = 1
}
enum ChatInfo {
    case group(groupInfo: GroupInfo, groupChatScope: Int?)
    var groupInfo: GroupInfo? { switch self { case .group(let g,_): return g } }
    var isSharedVault: Bool { groupInfo?.isSharedVault == true }
    var id: String { groupInfo!.id }
    var chatSettings: Settings? { groupInfo?.chatSettings }
""" + section(types, "    public func ntfsEnabled(chatItem:", "    public var chatSettings:").replace("public func", "func") + """
}
struct Chat { var chatInfo: ChatInfo }
protocol UserLike { var userId: Int64 { get } }
struct User: UserLike { var userId: Int64 = 1; var showNotifications = true; var hidden = false }
struct Contact { var chatSettings = Settings(); var groupId: Int64?; var id = "contact" }
struct Invitation { var user: User; var contact: Contact }
enum Entity {
    case rcvDirectMsgConnection(Int, Contact?)
    case rcvGroupMsgConnection(Int, GroupInfo, Int)
    case userContactConnection(Int, Contact)
}
struct NtfConn { var user = User(); var connEntity: Entity }
typealias ChatId = String
enum NSENotificationData {
    case connectionEvent(User, Entity), noNtf, callInvitation(Invitation)
    case messageReceived(any UserLike, ChatInfo, ChatItem)
    case contactConnected(any UserLike, Contact), contactRequest(any UserLike, Contact)
""" + section(nse, "    var isVaultMessage:", "\n}\n") + """
}
func xauXatIsProfileProtected(_ id: Int64) -> Bool { false }
func xauXatIsChatHidden(_ id: String) -> Bool { false }
""" + section(nse, "func defaultBestAttemptNtf(", "\n}\n") + """
}
func hasChatCtrl() -> Bool { true }
func isChatStoreOpen() -> Bool { true }
func chatControllerMatchesCurrentStorage() -> Bool { true }
func xauXatStorageScope() -> Int { 1 }
enum ChatType { case group }
struct AlertManager {
    static let shared = AlertManager()
    func showAlertMsg(title: String) {}
}
@MainActor final class Model {
    var currentUser: User? = User()
    var chatListRevision = 0
    var group = GroupInfo()
    var savingVaultAlerts = Set<String>()
    var commands: [MsgFilter] = []
    var fail = false
    func getGroupChat(_ id: Int64) -> Chat? { Chat(chatInfo: info) }
    var info: ChatInfo { .group(groupInfo: group, groupChatScope: nil) }
    func updateChatInfo(_ info: ChatInfo) { group = info.groupInfo! }
    func apiSetChatSettings(type: ChatType, id: Int64, chatSettings: Settings) async throws {
        precondition(chatSettings.favorite && !chatSettings.sendRcpts)
        commands.append(chatSettings.enableNtfs)
        if fail { throw CancellationError() }
    }
""" + section(model, "    @MainActor\n    func setVaultFileAlerts", "    private func updateChat(") + """
}
@main @MainActor enum VaultTests {
    static func main() async {
        defer { groupDefaults.removePersistentDomain(forName: suite) }
        let m = Model()
        let file = ChatItem()
        let text = ChatItem(file: nil)
        func noFallback(_ g: GroupInfo) -> Bool {
            if case .noNtf = defaultBestAttemptNtf(NtfConn(connEntity: .rcvGroupMsgConnection(1,g,1))) { return true }
            return false
        }
        precondition(!m.info.ntfsEnabled(chatItem: file) && noFallback(m.group))
        await m.setVaultFileAlerts(false, for: m.group, automatic: true)
        precondition(m.commands == [.none])
        m.fail = true
        await m.setVaultFileAlerts(true, for: m.group)
        precondition(!m.info.ntfsEnabled(chatItem: file) && m.savingVaultAlerts.isEmpty)
        m.fail = false
        await m.setVaultFileAlerts(true, for: m.group)
        precondition(m.info.ntfsEnabled(chatItem: file) && noFallback(m.group))
        let queued = NSENotificationData.messageReceived(User(), m.info, file)
        precondition(queued.isVaultMessage && !queued.xauXatShouldSuppress)
        precondition(NSENotificationData.messageReceived(User(hidden: true), m.info, file).xauXatShouldSuppress)
        m.group.membership.memberCurrent = false
        precondition(!m.info.ntfsEnabled(chatItem: file))
        m.group.membership.memberCurrent = true
        precondition(!m.info.ntfsEnabled(chatItem: text))
        precondition(!m.info.ntfsEnabled(chatItem: ChatItem(chatDir: .groupSnd)))
        precondition(!m.info.ntfsEnabled(chatItem: ChatItem(content: .event)))
        precondition(!m.info.ntfsEnabled(chatItem: ChatItem(isRcvNew: false)))
        precondition(!m.info.ntfsEnabled(chatItem: ChatItem(meta: Meta(itemDeleted: 1))))
        await m.setVaultFileAlerts(false, for: m.group, automatic: true)
        precondition(m.info.ntfsEnabled(chatItem: file))
        let second = Model()
        second.group.groupId = 2
        precondition(!second.info.ntfsEnabled(chatItem: file))
        second.group.groupId = 1
        second.group.membership.memberId = "other"
        precondition(!second.info.ntfsEnabled(chatItem: file))
        second.group.isSharedVault = false
        precondition(second.info.ntfsEnabled(chatItem: text) && !noFallback(second.group))
        second.group.chatSettings.enableNtfs = .mentions
        precondition(!second.info.ntfsEnabled(chatItem: file))
        precondition(second.info.ntfsEnabled(chatItem: ChatItem(meta: Meta(userMention: true))))
        m.fail = true
        await m.setVaultFileAlerts(false, for: m.group)
        precondition(!m.info.ntfsEnabled(chatItem: file) && queued.xauXatShouldSuppress)
        print("Shared vault file alerts, native mute, failure, isolation and normal groups passed.")
    }
}
"""

with tempfile.TemporaryDirectory() as tmp:
    source = Path(tmp) / "Alerts.swift"
    source.write_text(swift, encoding="utf-8")
    exe = Path(tmp) / ("alerts.exe" if sys.platform == "win32" else "alerts")
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", str(source), "-o", str(exe)], check=True)
    subprocess.run([str(exe)], check=True, timeout=15)
