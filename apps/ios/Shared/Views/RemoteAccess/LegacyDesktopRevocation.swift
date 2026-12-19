import SwiftUI
import SimpleXChat

// Old installations can still forget their saved controller credentials.
// This view never discovers, starts, or approves a desktop session.
struct LegacyDesktopRevocation: View {
    @EnvironmentObject private var model: ChatModel
    @Environment(\.scenePhase) private var phase
    @State private var records: [RemoteCtrlInfo] = []
    @State private var confirming = false
    @State private var busy = false
    @State private var refreshPending = false
    @State private var failed = false
    @State private var owner: Int64?
    @State private var scope = xauXatStorageScope()

    var body: some View {
        VStack {
            if !records.isEmpty {
                Button("Forget previous desktop pairings", role: .destructive) {
                    confirming = true
                }
                .disabled(busy)
                .alert("Forget all previous desktop pairings?", isPresented: $confirming) {
                    Button("Forget", role: .destructive) {
                        Task { await revoke() }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Desktop access is disabled. This removes saved pairings from this iPhone. It cannot erase copies already on a computer.")
                }
            }
            if failed {
                Button("Retry checking previous pairings") { Task { await refresh() } }
                    .disabled(busy)
            }
        }
        .task(id: model.currentUser?.userId) { await refresh() }
        .onChange(of: model.chatRunning) { _ in
            Task { await refresh() }
        }
        .onChange(of: phase) { state in
            if state == .active { Task { await refresh() } }
            else { confirming = false }
        }
    }

    private var current: Bool {
        !Task.isCancelled && phase == .active && owner != nil &&
            owner == model.currentUser?.userId && scope == xauXatStorageScope() &&
            model.chatRunning == true && hasChatCtrl() && isChatStoreOpen()
    }

    @MainActor private func finishOperation() {
        busy = false
        if refreshPending {
            refreshPending = false
            Task { await refresh() }
        }
    }

    @MainActor private func refresh() async {
        guard !busy else { refreshPending = true; return }
        busy = true
        defer { finishOperation() }
        records = []
        confirming = false
        failed = false
        owner = model.currentUser?.userId
        scope = xauXatStorageScope()
        guard current else {
            failed = !Task.isCancelled && phase == .active && owner != nil && model.chatRunning == true
            return
        }
        do {
            let saved = try await listRemoteCtrls()
            guard current else { return }
            if saved.contains(where: { $0.sessionState != nil }) {
                try await stopRemoteCtrl()
            }
            if current { records = saved }
        } catch { failed = current }
    }

    @MainActor private func revoke() async {
        guard !busy, current else { return }
        busy = true
        defer { finishOperation() }
        do {
            try await stopRemoteCtrl()
            for record in records {
                guard current else { return }
                try await deleteRemoteCtrl(record.remoteCtrlId)
                records.removeAll { $0.remoteCtrlId == record.remoteCtrlId }
            }
            failed = false
        } catch { failed = current }
    }
}
