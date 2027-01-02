//
//  FileUtils.swift
//  SimpleX (iOS)
//
//  Created by JRoberts on 15.04.2022.
//  Copyright © 2022 SimpleX Chat. All rights reserved.
//
// Spec: spec/services/files.md

import Foundation
import OSLog
import UIKit

let logger = Logger()

// image file size for complession
// Spec: spec/services/files.md#MAX_IMAGE_SIZE
public let MAX_IMAGE_SIZE: Int64 = 261_120 // 255KB

// Spec: spec/services/files.md#MAX_IMAGE_SIZE_AUTO_RCV
public let MAX_IMAGE_SIZE_AUTO_RCV: Int64 = MAX_IMAGE_SIZE * 2

// Spec: spec/services/files.md#MAX_VOICE_SIZE_AUTO_RCV
public let MAX_VOICE_SIZE_AUTO_RCV: Int64 = MAX_IMAGE_SIZE * 2

// Spec: spec/services/files.md#MAX_VIDEO_SIZE_AUTO_RCV
public let MAX_VIDEO_SIZE_AUTO_RCV: Int64 = 1_047_552 // 1023KB

// Spec: spec/services/files.md#MAX_FILE_SIZE_XFTP
public let MAX_FILE_SIZE_XFTP: Int64 = 1_073_741_824 // 1GB

// raised XFTP receive limits for files from a sender with a supporter badge (also investor) or a legend badge
public let MAX_FILE_SIZE_XFTP_SUPPORTER: Int64 = 2_147_483_648 // 2GB
public let MAX_FILE_SIZE_XFTP_LEGEND: Int64 = 5_368_709_120 // 5GB

public let MAX_FILE_SIZE_LOCAL: Int64 = Int64.max

public let MAX_FILE_SIZE_SMP: Int64 = 8000000

public let MAX_VOICE_MESSAGE_LENGTH = TimeInterval(300)

let CHAT_DB: String = "_chat.db"

let AGENT_DB: String = "_agent.db"

private let CHAT_DB_BAK: String = "_chat.db.bak"

private let AGENT_DB_BAK: String = "_agent.db.bak"

private let DECOY_STORAGE_DIRECTORY = ".local-profile"

// Spec: spec/database.md#getDocumentsDirectory
public func getDocumentsDirectory() -> URL {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
}

// Spec: spec/database.md#getGroupContainerDirectory
public func getGroupContainerDirectory() -> URL {
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: APP_GROUP_NAME)!
}

func getAppDirectory(_ scope: XauXatStorageScope = xauXatStorageScope()) -> URL {
    let base = dbContainerGroupDefault.get() == .group
        ? getGroupContainerDirectory()
        : getDocumentsDirectory()
    switch xauXatStorageSlot(scope) {
    case "primary": return base
    case "localProfile": return base.appendingPathComponent(DECOY_STORAGE_DIRECTORY, isDirectory: true)
    case let slot: return base.appendingPathComponent(DECOY_STORAGE_DIRECTORY + "-" + slot, isDirectory: true)
    }
}

/// XauXat keeps its live database, settings and received media off device and
/// iCloud backups. A user-initiated database export is written outside this
/// private container by the system document picker and is not affected.
///
/// Directory exclusions are refreshed at launch because file operations and
/// restores can reset the resource value.
@discardableResult
public func excludeFromSystemBackup(_ url: URL) -> Bool {
    let fm = FileManager.default
    guard fm.fileExists(atPath: url.path) else { return true }

    do {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excludedURL = url
        try excludedURL.setResourceValues(values)

        let applied = try excludedURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
        if !applied {
            logger.error("Backup exclusion was not applied to private app data")
        }
        return applied
    } catch {
        logger.error("Unable to exclude private app data from backup: \(error.localizedDescription)")
        return false
    }
}

/// Applies XauXat's no-cloud-backup policy to the complete private app
/// container. This covers the encrypted chat and agent databases, local media,
/// shared preferences used by extensions, wallpapers and temporary migration
/// data. Call this after creating or restoring app storage.
@discardableResult
public func protectPrivateAppDataFromSystemBackup() -> Bool {
    let privateLocations = [
        getAppDirectory(),
        getMigrationTempFilesDirectory()
    ]
    return privateLocations.reduce(true) { protected, url in
        excludeFromSystemBackup(url) && protected
    }
}

/// Creates the directories used by the currently selected local identity before
/// the native core opens its database. The decoy scope never reuses the primary
/// database, media, temporary files or wallpaper directories.
public func prepareXauXatStorageScope() throws {
    let fm = FileManager.default
    try fm.createDirectory(at: getAppDirectory(), withIntermediateDirectories: true)
    try fm.createDirectory(at: getAppFilesDirectory(), withIntermediateDirectories: true)
    try fm.createDirectory(at: getTempFilesDirectory(), withIntermediateDirectories: true)
    try fm.createDirectory(at: getMigrationTempFilesDirectory(), withIntermediateDirectories: true)
    try fm.createDirectory(at: getWallpaperDirectory(), withIntermediateDirectories: true)
    _ = protectPrivateAppDataFromSystemBackup()
}

/// Removes only the secondary local identity. The primary store is deliberately
/// addressed independently so this operation cannot delete it by accident.
public func deleteDecoyStorage() {
    guard xauXatStorageScope() == .primary else {
        logger.error("Refusing to remove the active local profile")
        return
    }
    removeExpressionLibraryKeys(.decoy)
    try? FileManager.default.removeItem(at: getAppDirectory(.decoy))
    _ = kcDecoyDatabasePassword.remove()
    xauXatRemoveVaultPINs(.decoy)
    _ = xauXatRemoveConversationLocks(.decoy)
    _ = xauXatRemoveHiddenChats(.decoy)
    _ = xauXatRemoveProtectedProfiles(.decoy)
    _ = xauXatRemoveProtectedProfilePasswords(.decoy)
    _ = xauXatRemoveCallWakeState(.decoy)
}

// Spec: spec/database.md#DB_FILE_PREFIX
let DB_FILE_PREFIX = "simplex_v1"

func getLegacyDatabasePath() -> URL {
    getDocumentsDirectory().appendingPathComponent("mobile_v1", isDirectory: false)
}

// Spec: spec/database.md#getAppDatabasePath
public func getAppDatabasePath(_ scope: XauXatStorageScope = xauXatStorageScope()) -> URL {
    if xauXatStorageSlot(scope) != "primary" {
        return getAppDirectory(scope).appendingPathComponent(DB_FILE_PREFIX, isDirectory: false)
    }
    return dbContainerGroupDefault.get() == .group
        ? getGroupContainerDirectory().appendingPathComponent(DB_FILE_PREFIX, isDirectory: false)
        : getLegacyDatabasePath()
}

func fileModificationDate(_ path: String) -> Date? {
    do {
        let attr = try FileManager.default.attributesOfItem(atPath: path)
        return attr[FileAttributeKey.modificationDate] as? Date
    } catch {
        return nil
    }
}

// Spec: spec/services/files.md#deleteAppDatabaseAndFiles
public func deleteAppDatabaseAndFiles() {
    let fm = FileManager.default
    let dbPath = getAppDatabasePath().path
    do {
        try fm.removeItem(atPath: dbPath + CHAT_DB)
        try fm.removeItem(atPath: dbPath + AGENT_DB)
    } catch let error {
        logger.error("Failed to delete all databases: \(error)")
    }
    try? fm.removeItem(atPath: dbPath + CHAT_DB_BAK)
    try? fm.removeItem(atPath: dbPath + AGENT_DB_BAK)
    try? fm.removeItem(at: getTempFilesDirectory())
    try? fm.removeItem(at: getMigrationTempFilesDirectory())
    try? fm.createDirectory(at: getTempFilesDirectory(), withIntermediateDirectories: true)
    try? fm.removeItem(at: getWallpaperDirectory())
    try? fm.createDirectory(at: getWallpaperDirectory(), withIntermediateDirectories: true)
    deleteAppFiles()
    _ = kcDatabasePassword.remove()
    if !hasDatabase() { xauXatRemoveVaultPINs(xauXatStorageScope()) }
    _ = xauXatRemoveContactInvitePolicies(xauXatStorageScope())
    _ = xauXatRemoveCallWakeState(xauXatStorageScope())
    storeDBPassphraseGroupDefault.set(true)
}

// Spec: spec/services/files.md#deleteAppFiles
public func deleteAppFiles() {
    let fm = FileManager.default
    removeExpressionLibraryKeys(xauXatStorageScope())
    do {
        try fm.removeItem(at: getAppFilesDirectory())
        try fm.createDirectory(at: getAppFilesDirectory(), withIntermediateDirectories: true)
        _ = protectPrivateAppDataFromSystemBackup()
    } catch {
        logger.error("FileUtils deleteAppFiles error: \(error.localizedDescription)")
    }
}

private func removeExpressionLibraryKeys(_ scope: XauXatStorageScope) {
    let directory = getAppDirectory(scope).appendingPathComponent("app_files", isDirectory: true)
    guard let entries = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
    for entry in entries where entry.lastPathComponent.hasPrefix("expressions-") {
        if let userID = Int64(entry.lastPathComponent.dropFirst("expressions-".count)) {
            xauXatRemoveExpressionLibraryKey(userID: userID, scope: scope)
        }
    }
}

public func fileSize(_ url: URL) -> Int? { // in bytes
    do {
        let val = try url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
        return val.totalFileAllocatedSize ?? val.fileAllocatedSize
    } catch {
        logger.error("FileUtils fileSize error: \(error.localizedDescription)")
        return nil
    }
}

public func directoryFileCountAndSize(_ dir: URL) -> (Int, Int)? { // size in bytes
    let fm = FileManager.default
    if let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey], options: [], errorHandler: { (_, error) -> Bool in
        logger.error("FileUtils directoryFileCountAndSize error: \(error.localizedDescription)")
        return false
    }) {
        var fileCount = 0
        var bytes = 0
        for case let url as URL in enumerator {
            fileCount += 1
            bytes += fileSize(url) ?? 0
        }
        return (fileCount, bytes)
    } else {
        return nil
    }
}

public func hasBackup(newerThan date: Date) -> Bool {
    let dbPath = getAppDatabasePath().path
    return hasBackupFile(dbPath + AGENT_DB_BAK, newerThan: date)
        && hasBackupFile(dbPath + CHAT_DB_BAK, newerThan: date)
}

private func hasBackupFile(_ path: String, newerThan date: Date) -> Bool {
    let fm = FileManager.default
    return fm.fileExists(atPath: path)
            && date <= (fileModificationDate(path) ?? Date.distantPast)
}

public func restoreBackup() throws {
    let dbPath = getAppDatabasePath().path
    try restoreBackupFile(fromPath: dbPath + AGENT_DB_BAK, toPath: dbPath + AGENT_DB)
    try restoreBackupFile(fromPath: dbPath + CHAT_DB_BAK, toPath: dbPath + CHAT_DB)
}

private func restoreBackupFile(fromPath: String, toPath: String) throws {
    let fm = FileManager.default
    if fm.fileExists(atPath: toPath) {
        try fm.removeItem(atPath: toPath)
    }
    try fm.copyItem(atPath: fromPath, toPath: toPath)
}

public func hasLegacyDatabase() -> Bool {
    if xauXatStoragePromotionPending(), dbContainerGroupDefault.get() == .documents,
       hasDecoyDatabase() { return true }
    if xauXatStorageSlot(.primary) != "primary" {
        return dbContainerGroupDefault.get() == .documents && hasDatabaseAtPath(getAppDatabasePath(.primary))
    }
    return hasDatabaseAtPath(getLegacyDatabasePath())
}

public func hasDatabase() -> Bool {
    hasDatabaseAtPath(getAppDatabasePath())
}

public func hasDecoyDatabase() -> Bool {
    hasDatabaseAtPath(getAppDatabasePath(.decoy))
}

/// Cryptographic erasure removes the selected database key before making a
/// best-effort deletion of that scope's encrypted databases and local files.
/// Losing the random Keychain key makes any surviving database blocks
/// inaccessible; file deletion is defense in depth, not the trust boundary.
@discardableResult
public func destroyXauXatStorage(_ scope: XauXatStorageScope) -> Bool {
    let keyRemoved: Bool
    switch scope {
    case .primary: keyRemoved = kcPrimaryDatabasePassword.remove()
    case .decoy: keyRemoved = kcDecoyDatabasePassword.remove()
    }
    guard keyRemoved else { return false }
    removeExpressionLibraryKeys(scope)
    xauXatRemoveVaultPINs(scope)
    _ = xauXatRemoveConversationLocks(scope)
    _ = xauXatRemoveHiddenChats(scope)
    _ = xauXatRemoveProtectedProfiles(scope)
    _ = xauXatRemoveProtectedProfilePasswords(scope)
    _ = xauXatRemoveContactInvitePolicies(scope)
    _ = xauXatRemoveCallWakeState(scope)
    _ = xauXatRemoveGroupAccessPolicies(scope)
    _ = xauXatRemoveOneTimeGroupInvites(scope)

    let fm = FileManager.default
    if xauXatStorageSlot(scope) != "primary" {
        try? fm.removeItem(at: getAppDirectory(scope))
    } else {
        let dbPath = getAppDatabasePath(scope).path
        for suffix in [CHAT_DB, AGENT_DB, CHAT_DB_BAK, AGENT_DB_BAK] {
            for sidecar in ["", "-wal", "-shm", "-journal"] {
                try? fm.removeItem(atPath: dbPath + suffix + sidecar)
            }
        }
        try? fm.removeItem(at: getAppDirectory(.primary).appendingPathComponent("app_files", isDirectory: true))
        try? fm.removeItem(at: getAppDirectory(.primary).appendingPathComponent("temp_files", isDirectory: true))
        try? fm.removeItem(at: getAppDirectory(.primary).appendingPathComponent("assets", isDirectory: true))
        try? fm.removeItem(at: getDocumentsDirectory().appendingPathComponent("migration_temp_files", isDirectory: true))
    }
    return keyRemoved
}

func hasDatabaseAtPath(_ dbPath: URL) -> Bool {
    let fm = FileManager.default
    return fm.isReadableFile(atPath: dbPath.path + AGENT_DB) &&
           fm.isReadableFile(atPath: dbPath.path + CHAT_DB)
}

public func removeLegacyDatabaseAndFiles() -> Bool {
    let dbPath = getLegacyDatabasePath()
    let appFiles = getDocumentsDirectory().appendingPathComponent("app_files", isDirectory: true)
    let fm = FileManager.default
    let r1 = nil != (try? fm.removeItem(atPath: dbPath.path + AGENT_DB))
    let r2 = nil != (try? fm.removeItem(atPath: dbPath.path + CHAT_DB))
    try? fm.removeItem(atPath: dbPath.path + AGENT_DB_BAK)
    try? fm.removeItem(atPath: dbPath.path + CHAT_DB_BAK)
    try? fm.removeItem(at: appFiles)
    return r1 && r2
}

// Spec: spec/services/files.md#getTempFilesDirectory
public func getTempFilesDirectory() -> URL {
    getAppDirectory().appendingPathComponent("temp_files", isDirectory: true)
}

private let xauXatProtectedVideoTempPrefix = "xauxat-protected-"

public func xauXatProtectedVideoTempURL() -> URL {
    getTempFilesDirectory().appendingPathComponent("\(xauXatProtectedVideoTempPrefix)\(UUID().uuidString).mp4")
}

public func xauXatProtectedFileTempURL(fileExtension: String?) -> URL {
    let safeExtension = (fileExtension ?? "")
        .lowercased()
        .filter { $0.isLetter || $0.isNumber }
        .prefix(16)
    let suffix = safeExtension.isEmpty ? "" : ".\(safeExtension)"
    return getTempFilesDirectory().appendingPathComponent("\(xauXatProtectedVideoTempPrefix)\(UUID().uuidString)\(suffix)")
}

public func removeStaleXauXatProtectedFiles() {
    guard let files = try? FileManager.default.contentsOfDirectory(
        at: getTempFilesDirectory(),
        includingPropertiesForKeys: nil
    ) else { return }
    for file in files where file.lastPathComponent.hasPrefix(xauXatProtectedVideoTempPrefix) {
        try? FileManager.default.removeItem(at: file)
    }
}

public func getMigrationTempFilesDirectory() -> URL {
    let base = xauXatStorageSlot(xauXatStorageScope()) != "primary" ? getAppDirectory() : getDocumentsDirectory()
    return base.appendingPathComponent("migration_temp_files", isDirectory: true)
}

// Spec: spec/services/files.md#getAppFilesDirectory
public func getAppFilesDirectory() -> URL {
    getAppDirectory().appendingPathComponent("app_files", isDirectory: true)
}

public func getAppFilePath(_ fileName: String) -> URL {
    getAppFilesDirectory().appendingPathComponent(fileName)
}

// Spec: spec/services/files.md#getWallpaperDirectory
public func getWallpaperDirectory() -> URL {
    getAppDirectory().appendingPathComponent("assets", isDirectory: true).appendingPathComponent("wallpapers", isDirectory: true)
}

public func getWallpaperFilePath(_ filename: String) -> URL {
    getWallpaperDirectory().appendingPathComponent(filename)
}

// Spec: spec/services/files.md#saveFile
public func saveFile(_ data: Data, _ fileName: String, encrypted: Bool) -> CryptoFile? {
    let filePath = getAppFilePath(fileName)
    do {
        if encrypted {
            let cfArgs = try writeCryptoFile(path: filePath.path, data: data)
            _ = excludeFromSystemBackup(filePath)
            return CryptoFile(filePath: fileName, cryptoArgs: cfArgs)
        } else {
            try data.write(to: filePath)
            _ = excludeFromSystemBackup(filePath)
            return CryptoFile.plain(fileName)
        }
    } catch {
        logger.error("FileUtils.saveFile error: \(error.localizedDescription)")
        return nil
    }
}

// Spec: spec/services/files.md#removeFile
public func removeFile(_ url: URL) {
    do {
        try FileManager.default.removeItem(atPath: url.path)
    } catch {
        logger.error("FileUtils.removeFile error: \(error.localizedDescription)")
    }
}

public func removeFile(_ fileName: String) {
    do {
        try FileManager.default.removeItem(atPath: getAppFilePath(fileName).path)
    } catch {
        logger.error("FileUtils.removeFile error: \(error.localizedDescription)")
    }
}

// Spec: spec/services/files.md#cleanupDirectFile
public func cleanupDirectFile(_ aChatItem: AChatItem) {
    if aChatItem.chatInfo.chatType == .direct {
        cleanupFile(aChatItem)
    }
}

// Spec: spec/services/files.md#cleanupFile
public func cleanupFile(_ aChatItem: AChatItem) {
    let cItem = aChatItem.chatItem
    let mc = cItem.content.msgContent
    if case .file = mc,
       let fileName = cItem.file?.fileSource?.filePath {
        removeFile(fileName)
    }
}

// Mirror the 7.1.10 core's one-day grace for sending, without narrowing incoming transfers.
// A missing expiry cannot establish eligibility to send an oversized file.
public func xauXatMaxSendXFTPFileSize(_ senderProfile: LocalProfile?, now: Date = Date()) -> Int64 {
    guard let badge = senderProfile?.localBadge,
          badge.status == .active,
          let expiry = badge.badge.badgeExpiry,
          expiry.addingTimeInterval(86_400) >= now else { return MAX_FILE_SIZE_XFTP }
    return getMaxFileSize(.xftp, senderProfile)
}

public func getMaxFileSize(_ fileProtocol: FileProtocol, _ senderProfile: LocalProfile? = nil) -> Int64 {
    switch fileProtocol {
    case .smp: MAX_FILE_SIZE_SMP
    case .local: MAX_FILE_SIZE_LOCAL
    // a sender's active badge raises the XFTP limit: legend to 5GB, any other (supporter/investor) to 2GB
    case .xftp:
        if let badge = senderProfile?.localBadge, badge.status == .active {
            badge.badge.badgeType == .legend ? MAX_FILE_SIZE_XFTP_LEGEND : MAX_FILE_SIZE_XFTP_SUPPORTER
        } else {
            MAX_FILE_SIZE_XFTP
        }
    }
}

// the profile of whoever sent a received chat item - the group member, or the direct chat's contact
public func ciSenderProfile(_ ci: ChatItem, _ chatInfo: ChatInfo) -> LocalProfile? {
    switch (ci.chatDir, chatInfo) {
    case let (.groupRcv(groupMember), _): return groupMember.memberProfile
    case let (.directRcv, .direct(contact)): return contact.profile
    default: return nil
    }
}

public struct RuntimeError: Error {
    let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var localizedDescription: String {
        return message
    }
}
