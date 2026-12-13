// The two SimpleXChat functions the notification extension Tor manager uses.
import Foundation

public var nseTestContainer = FileManager.default.temporaryDirectory
public var nseTestBackupExclusions: [URL] = []

public func getGroupContainerDirectory() -> URL { nseTestContainer }

public func excludeFromSystemBackup(_ url: URL) -> Bool {
    nseTestBackupExclusions.append(url)
    return true
}
