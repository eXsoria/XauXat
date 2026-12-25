import Foundation
import Darwin
import XauXatCore
import Tor

// Runs the production EmbeddedTorManager with the pinned wrapper and engine,
// a real Tor circuit and the production route probe. Between foreground
// checks the kernel reclaims this process's sockets as iOS does on suspension.
@main @MainActor struct Harness {
    static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
    static func say(_ text: String) { FileHandle.standardError.write(Data(("reclaim: " + text + "\n").utf8)) }
    static func require(_ value: Bool, _ message: String) {
        if !value { say("FAILED: " + message); exit(1) }
    }

    static func main() async throws {
        // "unpatched" withholds the reload, which leaves the manager with the
        // recovery it had before: the reported failure.
        let patched = !CommandLine.arguments.contains("unpatched")
        let manager = patched ? EmbeddedTorManager() : EmbeddedTorManager(reloadTorConfiguration: { false })
        var started = now()
        let first = try await manager.ensureReady()
        require(publishedTorPort == first, "A cold start must publish its verified port")
        say(String(format: "cold start ready in %.1f s", now() - started))

        for cycle in 1...3 {
            manager.invalidateReadiness()
            require(xauxat_reclaim_own_sockets() == 0, "The kernel must reclaim the sockets")
            try await Task.sleep(nanoseconds: 1_000_000_000)
            started = now()
            let port = try? await manager.ensureReady()
            let elapsed = String(format: "%.2f s", now() - started)
            if patched {
                require(port != nil && publishedTorPort == port && manager.hasCurrentRoute,
                        "Foreground \(cycle) must recover on the same runtime")
                say("foreground \(cycle): ready in \(elapsed) on the same runtime")
            } else {
                require(port == nil && publishedTorPort == nil && !manager.hasCurrentRoute,
                        "Without the reload foreground \(cycle) cannot recover")
                require(manager.diagnosticText.contains("last_failure=control_socket_refused"),
                        "The reclaimed control listener refuses every connection")
                say("foreground \(cycle): failed after \(elapsed), control_socket_refused, nothing published")
            }
        }
        let journal = manager.diagnosticText
        let rebuilds = journal.components(separatedBy: "tor controlRebuild\n").count - 1
        require(journal.contains("runtime_finished=false"), "The one C-Tor runtime must still be alive")
        if patched { require(rebuilds == 3, "Each reclaim needs exactly one control listener rebuild") }
        say(patched ? "PASSED: three reclaims recovered without a new process"
                    : "REPRODUCED: three reclaims stayed failed until a new process")
        exit(0)
    }
}
