import Foundation

// Checks the status the home screen shows for each network, chat and Tor state,
// using the app's own XauXatConnectionStatus.
@main
enum StatusChecks {
    static var failures = 0
    static var count = 0

    static func check(_ condition: @autoclosure () -> Bool, _ name: String) {
        count += 1
        if !condition() {
            failures += 1
            print("FAIL: \(name)")
        }
    }

    static func main() {
        typealias Status = XauXatConnectionStatus
        let routes: [Status.Route] = [.idle, .attempting, .failed]
        let flags = [false, true]

        for route in routes {
            for retrying in flags {
                for relaunch in flags {
                    check(Status.current(connected: true, online: true, requiresRelaunch: relaunch, route: route, retrying: retrying) == nil,
                          "nothing is shown while connected (\(route), retrying \(retrying), relaunch \(relaunch))")
                    for connected in flags {
                        check(Status.current(connected: connected, online: false, requiresRelaunch: relaunch, route: route, retrying: retrying) == .offline,
                              "no network is reported before anything else (\(route), connected \(connected))")
                    }
                    if relaunch {
                        check(Status.current(connected: false, online: true, requiresRelaunch: true, route: route, retrying: retrying) == .relaunchRequired,
                              "a stopped Tor process is reported whatever the route says (\(route), retrying \(retrying))")
                    }
                }
            }
        }

        func shown(_ route: Status.Route, retrying: Bool = false) -> Status? {
            Status.current(connected: false, online: true, requiresRelaunch: false, route: route, retrying: retrying)
        }
        check(shown(.attempting) == .connecting(attempting: true), "a running attempt is shown as connecting")
        check(shown(.idle) == .connecting(attempting: false), "no attempt yet is not shown as a running one")
        check(shown(.failed) == .unavailable, "a failed route is shown as unavailable, not as connecting")
        check(shown(.failed, retrying: true) == .connecting(attempting: true), "a manual retry is shown as a running attempt")
        check(shown(.idle, retrying: true) == .connecting(attempting: true), "a manual retry from idle is shown as a running attempt")

        let all: [Status] = [.offline, .relaunchRequired, .unavailable, .connecting(attempting: false), .connecting(attempting: true)]
        for status in all {
            let moving = status == .connecting(attempting: true)
            check(status.animatesBorder(onScreen: true, sceneActive: true, reduceMotion: false) == moving,
                  "only a running attempt moves the border (\(status))")
            check(!status.animatesBorder(onScreen: true, sceneActive: true, reduceMotion: true), "Reduce Motion keeps the border still (\(status))")
            check(!status.animatesBorder(onScreen: true, sceneActive: false, reduceMotion: false), "the border is still in the background (\(status))")
            check(!status.animatesBorder(onScreen: false, sceneActive: true, reduceMotion: false), "the border is still when not on screen (\(status))")
            check(!status.message.isEmpty, "every status has text (\(status))")
        }
        check(Set(all.map(\.message)).count == 4, "the four statuses read differently")
        check(Status.unavailable.canRetry && Status.connecting(attempting: true).canRetry && Status.connecting(attempting: false).canRetry,
              "retry is offered while connecting and after a failure")
        check(!Status.offline.canRetry && !Status.relaunchRequired.canRetry, "retry is not offered where it cannot help")

        // Only a "connecting" row that would appear from nothing waits, and not for long.
        let wait = Status.presentationDelay(from: nil, to: .connecting(attempting: true))
        check(wait > 0 && wait <= 0.5, "a new connecting row waits briefly")
        check(Status.presentationDelay(from: nil, to: .connecting(attempting: false)) == wait, "the same for an attempt not yet started")
        for problem: Status in [.offline, .relaunchRequired, .unavailable] {
            check(Status.presentationDelay(from: nil, to: problem) == 0, "a problem is shown at once (\(problem))")
            check(Status.presentationDelay(from: .connecting(attempting: true), to: problem) == 0, "a failure replaces connecting at once (\(problem))")
            check(Status.presentationDelay(from: problem, to: .connecting(attempting: true)) == 0, "a visible row changes at once (\(problem))")
            check(Status.presentationDelay(from: problem, to: nil) == 0, "a connection clears the row at once (\(problem))")
        }
        check(Status.presentationDelay(from: .connecting(attempting: true), to: nil) == 0, "connecting clears at once")
        check(Status.presentationDelay(from: nil, to: nil) == 0, "nothing to show, nothing to wait for")

        if failures > 0 {
            print("\(failures) of \(count) connection status checks failed.")
            exit(1)
        }
        print("\(count) connection status checks passed.")
    }
}
