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


app = (root / "apps/ios/Shared/SimpleXApp.swift").read_text(encoding="utf-8")
feature = app[app.index("enum XauXatPlusFeature:"):app.index("@MainActor\nprotocol XauXatPlusAuthorizing")]
status = app[app.index("enum XauXatPlusStatus:"):app.index("@MainActor\nfinal class XauXatPlusEntitlements")]
policy = app[app.index("    var hasAccess:", app.index("final class XauXatPlusEntitlements")):app.index("    func start()", app.index("final class XauXatPlusEntitlements"))]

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
    var isChannel = false
""" + section("    public var isSharedVault: Bool {\n        !useRelays", "    public var displayName:") + section("    public var canSendToGroup:", "    public var canManageInvitePermissions:") + """
}

""" + feature + status + """
enum XauXatPlusConfiguration { static var includedInBuild = false }
struct Entitlements {
    var status: XauXatPlusStatus
""" + policy + """
}
for state in [XauXatPlusStatus.checking, .notPurchased, .expired(expiresAt: nil), .revoked(at: nil), .unverified, .unavailable] {
    let plus = Entitlements(status: state)
    precondition(!plus.isAuthorized(for: .sharedVaults))
}
precondition(Entitlements(status: .active(expiresAt: nil, willAutoRenew: false)).isAuthorized(for: .sharedVaults))
XauXatPlusConfiguration.includedInBuild = true
precondition(Entitlements(status: .notPurchased).isAuthorized(for: .sharedVaults))

let decoder = JSONDecoder()
let encoder = JSONEncoder()
let legacy = try decoder.decode(GroupPreferences.self, from: Data("{}".utf8))
precondition(legacy.membersCanSend != false && legacy.sharedVault == nil)
let vaultData = try encoder.encode(GroupPreferences.sharedVaultDefaults)
let vault = try decoder.decode(GroupPreferences.self, from: vaultData)
precondition(vault.sharedVault == true && vault.files?.enable == .on)
precondition(vault.timedMessages?.enable == .off && vault.history?.enable == .off)
precondition(vault.fullDelete?.enable == .off && vault.directMessages?.enable == .off)
var shared = GroupInfo(membership: GroupMember(memberRole: .member), fullGroupPreferences: .sampleData)
precondition(!shared.isSharedVault)
shared.fullGroupPreferences.sharedVault = true
precondition(shared.isSharedVault && shared.canSendToGroup)
let savedVault = try encoder.encode(toGroupPreferences(shared.fullGroupPreferences))
let restored = try decoder.decode(FullGroupPreferences.self, from: savedVault)
precondition(restored.sharedVault == true)
shared.useRelays = true
precondition(!shared.isSharedVault)
shared.useRelays = false
shared.isChannel = true
precondition(!shared.isSharedVault)
shared.isChannel = false
shared.businessChat = true
precondition(!shared.isSharedVault)
print("Shared vault preferences, scope and Plus entitlement checks passed.")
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

subprocess.run([sys.executable, str(root / "scripts/ios/test-group-capacity.py")], check=True)
