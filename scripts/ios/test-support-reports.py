"""Run the iOS report policy against a synthetic roster and a recording chat API."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
chat = root / "apps/ios/Shared/Views/Chat"
view = (chat / "ChatView.swift").read_text(encoding="utf-8")
policy = view[view.index("private struct GroupReportDraft:"):view.index("private struct GroupReportView:")]
report = view[view.index("private struct GroupReportView:"):view.index("private func publicGroupEditor(")]
menu = view[view.index("        private func reportButton("):view.index("        var deleteMessagesTitle:")]
assert "composeState" not in menu + policy + report
assert "else if case .groupRcv = ci.chatDir {" in view
assert view.count("supportReportButton(.message)") >= 2
assert "apiReportMessage(" not in (chat / "ComposeMessage/ComposeView.swift").read_text(encoding="utf-8")
assert 'private var comment = ""' in report
assert "author.memberRole >= .moderator" in view and "supportReportButton(.moderator)" in view

share = (chat.parent / "Helpers/ShareSheet.swift").read_text(encoding="utf-8")
support = share[share.index("enum XauXatSafetyReport:"):share.index("func getTopViewController()")]
source = r"""
import Foundation
typealias LocalizedStringKey = String
// support
enum Role: Comparable { case observer, member, moderator, admin, owner }
enum ReportReason { case spam, other }
enum Feature { case reports }
struct Member {
    var groupMemberId: Int64 = 2
    var memberRole: Role = .member
    var memberActive = true, memberPending = false
}
struct Group {
    var groupId: Int64 = 3
    var membership = Member()
    var useRelays = false, isSharedVault = false
    var businessChat: Bool?
}
enum Info {
    case group(Group, Int?)
    var groupInfo: Group? { switch self { case .group(let g, _): return g } }
}
final class Chat {
    var id = "#3"
    var group = Group()
    var scope: Int?
    var chatInfo: Info { .group(group, scope) }
    var enabled = true
    func groupFeatureEnabled(_ feature: Feature) -> Bool { enabled }
}
struct ChatItem { let id: Int64 }
struct User { var userId: Int64 }
final class ChatModel {
    static let shared = ChatModel()
    var currentUser: User? = User(userId: 7)
    var chatId: String? = "#3"
}
var scope = 0
func xauXatStorageScope() -> Int { scope }
var members = [Member()]
var onLookup: () -> Void = {}
var sent: [String] = []
var items: [ChatItem]? = [ChatItem(id: 99)]
func apiListMembers(_ id: Int64) async -> [Member] {
    precondition(id == 3)
    onLookup()
    return members
}
func apiReportMessage(groupId: Int64, chatItemId: Int64, reportReason: ReportReason, reportText: String) async -> [ChatItem]? {
    precondition(groupId == 3 && chatItemId == 8)
    sent.append(reportText)
    return items
}
// policy
@main struct Tests {
    @MainActor static func main() async {
        precondition(XauXatSafetyReport.contact.title == "Report contact")
        precondition(XauXatSafetyReport.message.title == "Report message")
        precondition(XauXatSafetyReport.moderator.title == "Report message")
        let chat = Chat()
        func draft(_ reason: ReportReason) -> GroupReportDraft {
            GroupReportDraft(userId: 7, groupId: 3, item: ChatItem(id: 8), authorId: 2, reason: reason)
        }
        let d = draft(.other)
        func expect(_ outcome: GroupReportDraft.Outcome, _ comment: String = "report only") async {
            let actual = await d.submit(in: chat, comment: comment)
            precondition(outcome == actual, "Expected \(outcome), got \(actual)")
        }
        precondition(draft(.spam).validComment(""))
        await expect(.failed, "  \n\t")
        await expect(.sent)
        chat.group.membership.memberRole = .observer
        await expect(.sent)
        for role: Role in [.moderator, .admin, .owner] {
            members = [Member(memberRole: role)]
            await expect(.support)
        }
        members = [Member(groupMemberId: 42)]
        await expect(.failed)
        members = []
        await expect(.failed)
        members = [Member()]
        chat.group.membership.memberRole = .moderator
        await expect(.failed)
        chat.group.membership.memberRole = .member
        chat.group.membership.memberPending = true
        await expect(.failed)
        chat.group.membership.memberPending = false
        chat.enabled = false
        await expect(.failed)
        chat.enabled = true
        chat.scope = 1
        await expect(.failed)
        chat.scope = nil
        chat.group.isSharedVault = true
        await expect(.failed)
        chat.group.isSharedVault = false
        chat.group.useRelays = true
        await expect(.failed)
        chat.group.useRelays = false
        onLookup = { scope = 1 }
        await expect(.failed)
        scope = 0
        onLookup = { ChatModel.shared.currentUser = nil }
        await expect(.failed)
        ChatModel.shared.currentUser = User(userId: 7)
        onLookup = { ChatModel.shared.chatId = "#9" }
        await expect(.failed)
        ChatModel.shared.chatId = "#3"
        onLookup = {}
        precondition(sent == ["report only", "report only"])
        items = []
        await expect(.failed)
        items = nil
        await expect(.apiError)
        print("Group report routing, comments, roster changes and isolation passed.")
    }
}
"""
with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / "Reports.swift"
    path.write_text(source.replace("// policy", policy).replace("// support", support), encoding="utf-8")
    binary = path.with_suffix(".exe" if os.name == "nt" else "")
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", str(path), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True, timeout=30)
