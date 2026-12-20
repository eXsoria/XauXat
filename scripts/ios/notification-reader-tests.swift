import Foundation

struct DeviceToken {}
enum NtfTknStatus { case active }
enum NotificationsMode { case instant }
let unblock = DispatchSemaphore(value: 0)
var openStore = true
func isChatStoreOpen() -> Bool { openStore }
func hasChatCtrl() -> Bool { true }
func apiGetNtfToken() -> (DeviceToken?, NtfTknStatus?, NotificationsMode, String?) {
    // The real core blocked here in build 366. Only the main queue can
    // release this simulated read, so a synchronous main-thread call fails.
    DispatchQueue.main.async { unblock.signal() }
    precondition(unblock.wait(timeout: .now() + 2) == .success)
    return (nil, .active, .instant, nil)
}

@main @MainActor enum ReaderTests {
    static func main() async {
        let result = await readNotificationToken()
        precondition(result?.1 == .active)
        openStore = false
        let closed = await readNotificationToken()
        precondition(closed == nil)
        print("Notification read leaves the main queue responsive and skips closed stores.")
    }
}
