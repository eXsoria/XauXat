//
//  XauXatSystemCalls.swift
//  XauXat (iOS)
//
//  One incoming call can be announced by the call wake service, by the notification
//  extension and by its invitation, in any order. This keeps the identifier under
//  which iOS already shows it, so that it rings once. No side effects.
//

import Foundation

struct XauXatSystemCalls {
    private struct Entry {
        let chatId: String
        /// Chosen by the caller, so it only means something together with the contact.
        let wire: UUID
        let added: Date
        var live = true
        /// Whether only the service announced the call so far.
        var awaitsInvitation: Bool
    }

    enum Match: Equatable {
        case live(UUID)
        case closed
    }

    /// Longer than any announcement of a call may be late.
    private static let lifetime: TimeInterval = 10 * 60
    private var entries: [UUID: Entry] = [:]

    func match(chatId: String, wire: UUID) -> Match? {
        guard let (uuid, entry) = find(chatId, wire) else { return nil }
        return entry.live ? .live(uuid) : .closed
    }

    mutating func add(_ uuid: UUID, chatId: String, wire: UUID, awaitsInvitation: Bool, now: Date = Date()) {
        entries = entries.filter {
            now.timeIntervalSince($0.value.added) < Self.lifetime && !($0.value.chatId == chatId && $0.value.wire == wire)
        }
        entries[uuid] = Entry(chatId: chatId, wire: wire, added: now, awaitsInvitation: awaitsInvitation)
    }

    /// The identifier under which iOS shows the call of this invitation, if it does.
    mutating func invitationArrived(chatId: String, wire: UUID) -> UUID? {
        guard case let .live(uuid)? = match(chatId: chatId, wire: wire) else { return nil }
        entries[uuid]?.awaitsInvitation = false
        return uuid
    }

    /// The call behind this identifier, if its invitation is still to come.
    func awaited(_ uuid: UUID) -> (chatId: String, wire: UUID)? {
        guard let entry = entries[uuid], entry.live, entry.awaitsInvitation else { return nil }
        return (entry.chatId, entry.wire)
    }

    mutating func close(_ uuid: UUID) {
        entries[uuid]?.live = false
    }

    private func find(_ chatId: String, _ wire: UUID) -> (UUID, Entry)? {
        entries.first { $0.value.chatId == chatId && $0.value.wire == wire }.map { ($0.key, $0.value) }
    }
}
