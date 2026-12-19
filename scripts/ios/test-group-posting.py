#!/usr/bin/env python3
"""Exercise the iOS preference codec and posting policy without Apple UI frameworks."""
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / "apps/ios/SimpleXChat/ChatTypes.swift").read_text(encoding="utf-8")


def section(start, end):
    i = source.index(start)
    return source[i:source.index(end, i)]


swift = """
import Foundation
public struct ChatBotCommand: Codable, Hashable {}
public struct GroupMember { var memberRole: GroupMemberRole }
""" + section("public struct FullGroupPreferences:", "    public func iconColor(_ secondaryColor: Color)") + """
}
""" + section("public enum GroupMemberRole:", "public enum GroupMemberCategory:") + """
struct GroupInfo {
    var membership: GroupMember
    var fullGroupPreferences: FullGroupPreferences
    var businessChat: Bool? = nil
    var useRelays = false
""" + section("    public var canSendToGroup:", "    public var canManageInvitePermissions:") + """
}

let decoder = JSONDecoder()
let encoder = JSONEncoder()
let legacy = try decoder.decode(GroupPreferences.self, from: Data("{}".utf8))
precondition(legacy.membersCanSend != false)
var group = GroupInfo(membership: GroupMember(memberRole: .member), fullGroupPreferences: .sampleData)
precondition(group.canSendToGroup && group.fullGroupPreferences.directMessages.enable == .off)
for enabled in [nil, true, false] as [Bool?] {
    group.fullGroupPreferences.membersCanSend = enabled
    for role in GroupMemberRole.allCases {
        group.membership.memberRole = role
        let expected = enabled == false ? [.admin, .owner] : [GroupMemberRole.author, .member, .moderator, .admin, .owner]
        precondition(group.canSendToGroup == expected.contains(role))
    }
    for dm in [GroupFeatureEnabled.on, .off] {
        group.fullGroupPreferences.directMessages.enable = dm
        let data = try encoder.encode(toGroupPreferences(group.fullGroupPreferences))
        let saved = try decoder.decode(FullGroupPreferences.self, from: data)
        precondition(saved == group.fullGroupPreferences)
    }
}
group.membership.memberRole = .member
group.useRelays = true
precondition(group.canSendToGroup)
group.useRelays = false
group.businessChat = true
precondition(group.canSendToGroup)
print("Group posting defaults, roles, private messaging and preference round trips passed.")
"""
with tempfile.TemporaryDirectory() as tmp:
    test = Path(tmp) / "main.swift"
    test.write_text(swift, encoding="utf-8")
    executable = Path(tmp) / ("check.exe" if sys.platform == "win32" else "check")
    subprocess.run(["swiftc", str(test), "-o", str(executable)], check=True)
    subprocess.run([str(executable)], check=True)
