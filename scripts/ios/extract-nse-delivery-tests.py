"""Use the extension's real delivery, thread accounting and shutdown logic."""
from pathlib import Path
import sys

source = (Path(sys.argv[1]) / "apps/ios/SimpleX NSE/NotificationService.swift").read_text(encoding="utf-8")

def function(name):
    start = source.index("func " + name + "(")
    opening = source.index("{", start)
    depth = 1
    end = opening + 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[start:end] + "\n"

assert "guard NSEThreads.shared.startThread(thread, service)" in function("startChat")
assert "contentHandler(receivedNtf)" not in "\n".join(
    line for line in function("didReceive").splitlines() if not line.strip().startswith("//")
)
delivery = source[source.index("func deliverBestAttemptNtf("):source.index("private func deliverNotification(")]
delivery = delivery.replace("private func endFilteredCall(", "func endFilteredCall(")
threads = source[source.index("class NSEThreads {"):source.index("    private var droppedNotifications")]
threads += "".join(function(name) for name in ["newThread", "startThread", "endThread", "isLastActiveThread"])
threads += source[source.index("    var noThreads:"):source.index("// NotificationEntity is")]
Path(sys.argv[2]).write_text(
    "import Foundation\n" + threads + "\nextension NotificationService {\n" + delivery + "\n}\n"
    + function("finishIdleNSE") + function("suspendChat") + function("chatSuspended")
)
