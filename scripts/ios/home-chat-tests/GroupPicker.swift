import Foundation

// Dependencies of the production functions extracted by make-project.py.
struct KeyChainItem { let forKey: String }
let kcConversationLocks = KeyChainItem(forKey: "locks")
let kcHiddenChats = KeyChainItem(forKey: "hidden")
let xauXatStorageRolesLock = NSRecursiveLock()
enum VaultStorageError: Error { case unavailable }
var records = [String: Data]()
var unavailable = false
typealias XauXatStorageScope = Int
func deleteItem(forKey key: String) -> Bool { false }
func setItemData(_ data: Data, forKey key: String) -> Bool { false }
func xauXatStorageScope() -> Int { 1 }
func xauXatResolvedKeychainName(_ key: String) -> String? { key }
func readItemData(forKey key: String) throws -> Data? {
    if unavailable { throw VaultStorageError.unavailable }
    return records[key]
}

struct Contact {
    let apiId: Int64
    var id: String { "@\(apiId)" }
    var displayName: String { id }
    var sendMsgToConnect = false
}
struct Info { let contact: Contact?; var sendMsgEnabled = true }
struct Chat { let chatInfo: Info }
struct GroupMember { let memberContactId: Int64?; var memberCurrent = true }
struct GMember { let wrapped: GroupMember }
struct ChatModel {
    static let shared = ChatModel()
    let chats = (1...4).map { Chat(chatInfo: Info(contact: Contact(apiId: Int64($0)))) }
}

enum GroupMemberRole { case member }
enum Command { case apiAddMember(groupId: Int64, contactId: Int64, memberRole: GroupMemberRole) }
enum ChatResponse2 {
    case sentGroupInvitation(Int, Int, Int, GroupMember)
    var unexpected: Error { VaultStorageError.unavailable }
}
var hideOnCapacityCheck = false
var sent = 0
func apiRequireXauXatGroupCapacity(_ id: Int64, allowLargeGroup: Bool) async throws -> Int {
    if hideOnCapacityCheck { records["hidden"] = Data(#"["@2","@4"]"#.utf8) }
    return 1
}
func chatSendCmd(_ cmd: Command) async throws -> ChatResponse2 {
    sent += 1
    return .sentGroupInvitation(0, 0, 0, GroupMember(memberContactId: 4))
}

@main struct GroupPickerChecks {
    @MainActor static func main() async throws {
        let members = [GMember(wrapped: GroupMember(memberContactId: 3))]
        func available() -> [Int64] { filterMembersToAdd(members).map(\.apiId) }
        precondition(available() == [1, 2, 4])
        records["locks"] = Data(#"["@1"]"#.utf8)
        records["hidden"] = Data("invalid".utf8)
        precondition(available().isEmpty)
        records["hidden"] = Data(#"["@2"]"#.utf8)
        unavailable = true
        precondition(available().isEmpty)
        unavailable = false
        precondition(available() == [4])
        records["locks"] = try JSONEncoder().encode(["@1": Data([1])])
        precondition(available() == [4])
        _ = try await apiAddMember(5, 4, .member, stillEligible: { available().contains(4) })
        precondition(sent == 1)
        hideOnCapacityCheck = true
        do {
            _ = try await apiAddMember(5, 4, .member, stillEligible: { available().contains(4) })
            fatalError("Invited a contact hidden during the capacity check")
        } catch is CancellationError {}
        precondition(sent == 1)
    }
}
