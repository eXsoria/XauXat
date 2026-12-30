import Foundation

enum Message { case file(String), image, xauXatImage, video, voice(String, Int) }
struct Content {
    let caption: String
    var msgContent: Message? { .file(caption) }
    func text(isChannel: Bool) -> String { caption }
}
enum Format { case secret }
struct Part { let text: String; let format: Format? }
struct ChatItem {
    struct Meta { let itemDeleted: Bool? = nil }
    let meta = Meta()
    let content: Content
    let formattedText: [Part]? = nil
    func text(isChannel: Bool) -> String { content.caption.isEmpty ? "private.pdf" : content.caption }
}
func durationText(_ duration: Int) -> String { String(duration) }
func xauXatIsAnyCodeLockedContent(_ text: String) -> Bool { text == "locked" }
func xauXatCodeLockedPreviewText(_ text: String) -> String { "Protected file" }

for (caption, expected) in [("", "File"), ("caption", "caption"), ("locked", "Protected file")] {
    let item = ChatItem(content: Content(caption: caption))
    precondition(item.xauXatPreviewText(isChannel: false) == expected)
    precondition(item.xauXatSpokenText(isChannel: true) == expected)
}
