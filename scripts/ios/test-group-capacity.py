#!/usr/bin/env python3
"""Exercise the actual iOS admission policy with a deterministic member list."""
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
shared = root / "apps/ios/Shared"
api = (shared / "Model/SimpleXAPI.swift").read_text(encoding="utf-8")
types = (shared.parent / "SimpleXChat/ChatTypes.swift").read_text(encoding="utf-8")


def section(source, start, end):
    i = source.index(start)
    return source[i:source.index(end, i)]


for path in [
    "SimpleXApp.swift", "Model/SimpleXAPI.swift", "Views/Chat/Group/AddGroupMembersView.swift",
    "Views/Chat/Group/GroupLinkView.swift", "Views/Chat/ComposeMessage/ContextPendingMemberActionsView.swift",
]:
    source = (shared / path).read_text(encoding="utf-8")
    for marker in ("largeGroups", "allowLargeGroup", "XAUXAT_FREE_GROUP_MEMBER_LIMIT",
                   "XAUXAT_PLUS_GROUP_MEMBER_LIMIT", "on the current plan", "for the current plan"):
        if marker in source:
            raise AssertionError(f"{path} still uses {marker}")

swift = """
import Foundation
""" + section(types, "public enum GroupMemberStatus:", "    public var text:") + """
}
struct GroupMember {
    let memberStatus: GroupMemberStatus
""" + section(types, "    public var memberCurrent: Bool", "    public var memberPending:") + """
}
struct GroupInfo { let membership: GroupMember }
struct Group { let groupInfo: GroupInfo; let members: [GroupMember] }
enum Command { case apiListMembers(groupId: Int64) }
enum ChatResponse2 {
    case groupMembers(Int, Group)
    case failed
    var unexpected: Error { CocoaError(.fileReadUnknown) }
}
func chatSendCmd(_ cmd: Command) async throws -> ChatResponse2 {
    let count: Int
    switch cmd {
    case let .apiListMembers(groupId): count = Int(groupId)
    }
    guard count >= 2 else { return .failed }
    let g = GroupInfo(membership: GroupMember(memberStatus: .memCreator))
    var statuses = [GroupMemberStatus](repeating: .memConnected, count: count - 2)
    statuses += [.memInvited, .memPendingApproval, .memPendingReview, .memRejected,
                 .memRemoved, .memLeft, .memGroupDeleted, .memUnknown]
    return .groupMembers(0, Group(groupInfo: g, members: statuses.map { GroupMember(memberStatus: $0) }))
}
""" + section(api, "let XAUXAT_GROUP_MEMBER_LIMIT =", "private func xauxatPrivateGroupProfile") + section(
    api, "private func xauxatGroupSeatOccupied", "func apiEnsureXauXatGroupAdmission"
) + """
@main struct GroupCapacityTests {
    static func main() async throws {
        for n in [19, 20, 21, 99, 100, 101] {
            let capacity = try await apiXauXatGroupCapacity(Int64(n))
            precondition(capacity.limit == 100 && capacity.occupied == n)
            precondition(capacity.remaining == max(0, 100 - n))
            precondition(capacity.isFull == (n >= 100))
        }
        _ = try await apiRequireXauXatGroupCapacity(20, adding: 80)
        _ = try await apiRequireXauXatGroupCapacity(99)
        do {
            _ = try await apiRequireXauXatGroupCapacity(99, adding: 2)
            fatalError("Batch exceeds available seats")
        } catch XauXatGroupLimitError.insufficientCapacity(remaining: 1, limit: 100) {}
        for n: Int64 in [100, 101] {
            do {
                _ = try await apiRequireXauXatGroupCapacity(n)
                fatalError("Full group admitted a new member")
            } catch XauXatGroupLimitError.reached(limit: 100) {}
        }
        do {
            _ = try await apiRequireXauXatGroupCapacity(0)
            fatalError("List failure treated as available capacity")
        } catch is CocoaError {}
        print("Group admission counts, limits and batch checks passed.")
    }
}
"""

with tempfile.TemporaryDirectory() as tmp:
    test = Path(tmp) / "GroupCapacity.swift"
    test.write_text(swift, encoding="utf-8")
    executable = Path(tmp) / ("check.exe" if sys.platform == "win32" else "check")
    subprocess.run(["swiftc", "-parse-as-library", str(test), "-o", str(executable)], check=True)
    subprocess.run([str(executable)], check=True)
