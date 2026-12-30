#!/usr/bin/env python3
"""Run the composer's send completion and chat draft restoration with synthetic state."""
from pathlib import Path
import subprocess
import tempfile

ios = Path(__file__).resolve().parents[2] / "apps/ios/Shared"
composer = (ios / "Views/Chat/ComposeMessage/ComposeView.swift").read_text()
chat = (ios / "Views/Chat/ChatView.swift").read_text()
model = (ios / "Model/ChatModel.swift").read_text()
editor = (ios / "Views/Chat/ComposeMessage/NativeTextEditor.swift").read_text()


def section(source, start, end):
    first = source.index(start)
    return source[first:source.index(end, first)]


finish = section(composer, "        await MainActor.run {\n            defer { textHandoff.cancel() }",
                 "        return sent").split("await MainActor.run {", 1)[1].rsplit("}", 1)[0]
sections = {
    "// draft kind": section(composer, "    var retryableMessageDraft:", "    var manyMediaPreviews:"),
    "// capture": section(composer, "        let submittedDraftRevision =", "        let attachmentPreparationStarted"),
    "// revision": section(model, "    private(set) var draftRevision:", "    // chat id with chat scope").replace("@Published ", ""),
    "// cleanup": section(composer, "    private func clearCurrentDraft(", "    // Spec:").replace("private ", ""),
    "// restore": section(chat, "        if chatModel.draftChatId == draftChatId(cInfo.id,", "        if chat.chatStats.unreadChat"),
    "// complete": finish,
    "// show": section(editor, "    private func show(", "\n}\n").replace("private ", ""),
    "// redraw": section(editor, "        if !disableEditing { handoff?.settling = false }", "        if field.placeholder != placeholder"),
    "// handoff": section(editor, "final class ComposerTextHandoff", "struct NativeTextEditor:"),
}
fixture = """
import Foundation

enum Preview { case noPreview, linkPreview, chatLinkPreview, voicePreview, mediaPreviews, filePreview }
struct ComposeState {
    var message = ""
    var preview = Preview.noPreview
    var liveMessage: Int?
    var noPreview: Bool { preview == .noPreview }
    var editing = false, forwarding = false, reporting = false, inProgress = false
    // draft kind
}
enum ChatType { case direct, local }
struct Info {
    var chatType = ChatType.direct
    var id = "test-chat"
    func groupChatScope() -> Int { 0 }
}
struct Chat {
    var chatInfo = Info()
    var id: String { chatInfo.id }
}
final class Model {
    // revision
    var draftChatId: String?
}
func draftChatId(_ id: String, _ scope: Int) -> String { id }
final class CustomUITextField {
    var text: String?
    var typedTexts: [String] = []
    var markedTextRange: Int?
    var textAlignment = 0
    var placeholder: String?
    func updateFont() {}
    func updateHeight(updateBindingNow: Bool) {}
    func replaceText(_ newText: String) { text = newText }
}
func alignment(_ text: String) -> Int { 0 }
/// The state of the composer. During a redraw it can still give an earlier text.
@propertyWrapper final class Message {
    var current: String
    var redrawing: String?
    init(wrappedValue: String) { current = wrappedValue }
    var wrappedValue: String { get { redrawing ?? current } set { current = newValue } }
}
struct Editor {
    @Message var text = ""
    var disableEditing = false
    var handoff: ComposerTextHandoff?
    var placeholder: String?
    let field = CustomUITextField()
    // show
    func update() {
        // redraw
    }
    /// SwiftUI redraws the field, with an earlier text if given.
    func redraw(with earlier: String? = nil) {
        _text.redrawing = earlier
        update()
        _text.redrawing = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    func set(_ value: String) { _text.current = value }
    func type(_ added: String) {
        field.text = (field.text ?? "") + added
        field.typedTexts.append(field.text!)
        _text.current = field.text!
    }
}
// handoff

final class Composer {
    var chat = Chat()
    let chatModel = Model()
    var saveLastDraft = true
    var codeLockCode: String?
    var composeState = ComposeState(message: "draft")
    var textHandoff = ComposerTextHandoff()
    var selectedRange = NSRange()
    init() {
        chatModel.draft = composeState
        chatModel.draftChatId = chat.id
    }
    func clearState(live: Bool) {
        if !live { composeState = ComposeState() }
    }
    // cleanup
    func restore() {
        let cInfo = chat.chatInfo
        // restore
    }
    func send(result sent: Int?, live: Bool = false, whilePending: () -> Void = {}) {
        // capture
        textHandoff.begin(composeState.message)
        composeState.inProgress = true
        whilePending()
        // complete
    }
}

var failures = 0
func check(_ result: Bool, _ name: String) {
    print((result ? "PASS " : "FAIL ") + name)
    if !result { failures += 1 }
}
for (preview, name) in [(Preview.noPreview, "text"), (.linkPreview, "link"),
                        (.voicePreview, "voice")] {
    let rejected = Composer()
    rejected.composeState.preview = preview
    rejected.send(result: nil)
    check(rejected.composeState.message == "draft" && !rejected.composeState.inProgress,
          "rejected " + name + " remains editable")
    let accepted = Composer()
    accepted.composeState.preview = preview
    accepted.send(result: 1)
    accepted.restore()
    check(accepted.composeState.message.isEmpty, "accepted " + name + " stays cleared after reopening")
}
for preview in [Preview.mediaPreviews, .filePreview, .noPreview] {
    let rejected = Composer()
    rejected.chat.chatInfo.chatType = .local
    rejected.composeState.preview = preview
    rejected.composeState.forwarding = preview == .noPreview
    rejected.composeState.message = "caption"
    rejected.send(result: nil)
    check(rejected.composeState.message == "caption" && !rejected.composeState.inProgress
          && rejected.composeState.preview == preview
          && rejected.composeState.forwarding == (preview == .noPreview),
          "rejected vault selection remains editable")
}
let other = Composer()
other.chatModel.draftChatId = "other-chat"
other.send(result: 1)
check(other.chatModel.draft != nil, "another chat keeps its draft")

let newer = Composer()
newer.send(result: 1) {
    newer.chatModel.draft = ComposeState(message: "replacement")
}
check(newer.chatModel.draft?.message == "replacement", "replacement draft survives late completion")

let forward = Composer()
forward.composeState.forwarding = true
forward.send(result: 1)
check(forward.composeState.message == "draft", "forward restores existing draft")

let typing = Composer()
typing.send(result: 1) { typing.composeState.message = "draftnext" }
check(typing.composeState.message == "next" && typing.selectedRange.location == 4, "text typed while sending is the next message")
let failed = Composer()
failed.send(result: nil) { failed.composeState.message = "draftnext" }
check(failed.composeState.message == "draftnext" && failed.textHandoff.submitted == nil, "a rejected message keeps everything typed")
let switched = Composer()
switched.send(result: 1) { switched.chat.chatInfo.id = "second-chat"; switched.composeState.message = "other" }
check(switched.composeState.message == "other" && switched.textHandoff.submitted == nil, "a finished send does not touch another chat")
for (sent, typed, saves, draft) in [(nil, "draft", true, "draft"), (nil, "draftnext", true, "draftnext"),
                                    (1, "draft", true, nil), (1, "draftnext", true, "next"),
                                    (nil, "draft", false, nil)] as [(Int?, String, Bool, String?)] {
    let left = Composer()
    left.saveLastDraft = saves
    left.send(result: sent) {
        left.clearCurrentDraft()
        left.textHandoff.leftText = typed
    }
    check(left.chatModel.draft?.message == draft && (draft == nil || left.chatModel.draftChatId == left.chat.id),
          "leaving while " + (sent == nil ? "a rejected" : "an accepted") + " message is sent keeps " + (draft ?? "no draft"))
}
for result in [nil, 1] as [Int?] {
    let protected = Composer()
    protected.codeLockCode = "123456"
    protected.send(result: result) {
        protected.clearCurrentDraft()
        protected.codeLockCode = nil
        protected.textHandoff.leftText = "draftnext"
    }
    check(protected.chatModel.draft == nil && protected.chatModel.draftChatId == nil,
          "closing a protected send never restores a plain draft")
}
let replaced = Composer()
replaced.send(result: nil) { replaced.textHandoff.leftText = "draft"; replaced.chatModel.draft = ComposeState(message: "newer") }
check(replaced.chatModel.draft?.message == "newer", "a rejected message does not replace a newer draft")

let editor = Editor()
editor.field.text = ""
editor.type("Todos")
editor.type(" ")
editor.redraw(with: "Todos")
check(editor.field.text == "Todos ", "a late redraw keeps the latest key")
editor.redraw()
editor.type("o")
editor.type("s")
editor.redraw(with: "Todos ")
check(editor.field.text == "Todos os", "a late redraw with the last text shown keeps what was typed since")
editor.redraw()
editor.type(" PRs")
editor.set("Todos os")
editor.redraw()
check(editor.field.text == "Todos os", "the app can go back to the last text shown")
editor.set("replaced")
editor.redraw()
editor.type("!")
editor.redraw(with: "replaced")
check(editor.field.text == "replaced!", "typing after the app replaced the text survives a late redraw")
editor.set("")
editor.redraw()
check(editor.field.text == "", "the app can clear the field")
exit(failures == 0 ? 0 : 1)
"""
for label, production in sections.items():
    assert fixture.count(label + "\n") == 1, label
    fixture = fixture.replace(label + "\n", production + "\n")

with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    test = root / "ComposeDraft.swift"
    test.write_text(fixture)
    subprocess.run(["xcrun", "swift", "-module-cache-path", str(root / "modules"), str(test)], check=True)
