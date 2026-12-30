#!/usr/bin/env python3
"""Exercise the actual foreground send gate with a held recovery and no network."""
from pathlib import Path
import os
import subprocess
import tempfile

ios = Path(__file__).resolve().parents[2] / "apps/ios/Shared"
compose = (ios / "Views/Chat/ComposeMessage/ComposeView.swift").read_text(encoding="utf-8")
api = (ios / "Model/SimpleXAPI.swift").read_text(encoding="utf-8")
chat = (ios / "Views/Chat/ChatView.swift").read_text(encoding="utf-8")


def section(source, start, end):
    first = source.index(start)
    return source[first:source.index(end, first)]


source = """
import Foundation

enum Session { case suspended, running, unlockRequired }
enum Phase { case active, background }
enum Kind { case direct, local }
struct Info {
    var chatType = Kind.direct, sendMsgEnabled = true, id = "@1"
    func groupChatScope() -> Int { 0 }
}
struct Chat {
    var chatInfo = Info()
    var id: String { chatInfo.id }
}
struct State {
    var message = "hello", contextItem = 0
    var noPreview = true, retryableMessageDraft = true, inProgress = false, forwarding = false
    var empty: Bool { message.isEmpty }
}
struct Destination: Equatable { let chatId: String, owner: Int }
class Model {
    var chatId = "@1", owner = 1
    var chatRunning: Bool? = false, localChatReady = true
    var draft: State?
    var draftChatId: String?
}
func draftChatId(_ id: String, _ scope: Int) -> String { id }
@MainActor var state = Session.suspended
@MainActor func xauXatRecoverySessionState() -> Session { state }
func xauXatAppIsForeground() -> Bool { true }
@MainActor var alerts = 0
@MainActor func showSendSessionError(_ error: Error? = nil) { alerts += 1 }
@MainActor final class XauXatConnectionRecoveryManager {
    static let shared = XauXatConnectionRecoveryManager()
    enum Scope { case all }
    enum Reason { case foreground }
    var watched: UUID?
    func directSendStarted(_ token: UUID, timeout: TimeInterval) { watched = token }
    var release: CheckedContinuation<Void, Error>?
    func reconnect(_ scope: Scope, reason: Reason) async throws {
        precondition(release == nil)
        defer { release = nil }
        try await withCheckedThrowingContinuation { release = $0 }
    }
}

@MainActor final class OutboundDeliveryManager {
    static let shared = OutboundDeliveryManager()
    var started = 0
    func beginSend() -> UUID { started += 1; return UUID() }
}
enum Network { case none, cellular, wifi }
struct ChatModel {
    static let shared = ChatModel()
    var networkInfo: ChatModel { self }
    var networkType = Network.wifi
}
struct Config { var tcpTimeout: Config { self }; var interactiveTimeout = 1_000_000 }
func getNetCfg() -> Config { Config() }
// command guard

@propertyWrapper final class Box<T> {
    var wrappedValue: T
    init(wrappedValue: T) { self.wrappedValue = wrappedValue }
}
@MainActor struct Composer {
    var chat = Chat()
    let chatModel = Model(), codeLockCode: String? = nil
    // local submission
    var canSubmit: Bool { canSubmitMessage }
    @Box var composeState = State()
    @Box var scenePhase = Phase.active
    @Box var pendingTextSend: UUID? = nil
    @Box var sent = 0
    var photoDestination: Destination? { Destination(chatId: chat.id, owner: chatModel.owner) }
    func sendMessageAsync(_ text: String?, live: Bool, ttl: Int?, sign: Bool) async -> Int {
        precondition(state == .running && ttl == 42 && sign && !live && composeState.message == "hello")
        sent += 1
        return 1
    }
    func tap() { performSendMessage(ttl: 42, sign: true) }
    // wait and tap
        fatalError("Suspended text reached the ordinary send path")
    }
    // save
    final class Handoff { var leftText: String? }
    let textHandoff = Handoff()
    func leaveAndReturn() {
        // cancel on exit
        let saveLastDraft = true
        if composeState.inProgress { fatalError("Draft would be lost") }
        // save on exit
        composeState = State(message: "")
        let cInfo = chat.chatInfo
        // restore
    }
}

@main @MainActor struct Tests {
    static func main() async throws {
        let recovery = XauXatConnectionRecoveryManager.shared
        let delivery = OutboundDeliveryManager.shared
        var offline = Composer()
        precondition(!offline.canSubmit)
        offline.leaveAndReturn()
        precondition(offline.composeState.message == "hello" && offline.sent == 0)
        offline.chat.chatInfo.chatType = .local
        precondition(offline.canSubmit)
        offline.chatModel.localChatReady = false
        precondition(!offline.canSubmit)
        offline.chat.chatInfo.chatType = .direct
        offline.chatModel.localChatReady = true
        offline.chatModel.chatRunning = true
        precondition(offline.canSubmit && offline.sent == 0)
        print("PASS offline vault and draft admission")
        for blocked in [Session.suspended, .unlockRequired] {
            state = blocked
            precondition(beginDirectSend() == nil && delivery.started == 0 && recovery.watched == nil)
        }
        state = .running
        let accepted = beginDirectSend()
        precondition(accepted != nil && recovery.watched == accepted && delivery.started == 1)
        print("PASS command admission")
        for action in ["resume", "refused", "leave", "edit", "quote", "profile", "background", "locked", "timeout"] {
            alerts = 0
            state = .suspended
            let view = Composer()
            view.tap()
            view.tap()
            while recovery.release == nil { await Task.yield() }
            precondition(!view.composeState.inProgress && view.pendingTextSend != nil && view.sent == 0)
            switch action {
            case "leave": view.leaveAndReturn()
            case "edit": view.composeState.message = "changed"
            case "quote": view.composeState.contextItem = 1
            case "profile": view.chatModel.owner = 2
            case "background": view.scenePhase = .background
            case "timeout":
                while view.pendingTextSend != nil { try await Task.sleep(nanoseconds: 20_000_000) }
                precondition(alerts == 1)
            default: break
            }
            if action == "refused" {
                recovery.release!.resume(throwing: URLError(.cannotConnectToHost))
            } else {
                state = action == "locked" ? .unlockRequired : .running
                recovery.release!.resume()
            }
            while recovery.release != nil || view.pendingTextSend != nil { await Task.yield() }
            precondition(view.sent == (action == "resume" ? 1 : 0))
            precondition(!view.composeState.inProgress && view.composeState.message == (action == "edit" ? "changed" : "hello"))
            precondition(alerts == (["refused", "locked", "timeout"].contains(action) ? 1 : 0))
            print("PASS", action)
        }
    }
}
"""
source = source.replace("// local submission", section(compose, "    private var canSubmitMessage:", "    // Spec:"))
source = source.replace("// wait and tap", section(compose, "    @MainActor\n    private func waitForTextSession", "        // Hand off the snapshot"))
source = source.replace("// save\n", section(compose, "    private func saveCurrentDraft()", "    // Spec:"))
source = source.replace("// cancel on exit", section(compose, "        .onDisappear {", "            voiceRecordingViewVisible").split("{", 1)[1])
source = source.replace("// save on exit", section(compose, "                if saveLastDraft {\n                    saveCurrentDraft()", "            } else {"))
source = source.replace("// restore", section(chat, "        if chatModel.draftChatId == draftChatId(cInfo.id,", "        if chat.chatStats.unreadChat"))
source = source.replace("// command guard", section(api, "@MainActor\nprivate func beginDirectSend()", "private func processSendMessageCmd("))
assert "guard let token = await beginDirectSend() else { return nil }" in api

with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / "TextSend.swift"
    path.write_text(source, encoding="utf-8")
    binary = path.with_suffix(".exe" if os.name == "nt" else "")
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", str(path), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True, timeout=30)
