import Foundation
import Vision
import Darwin

// Captures should only see the privacy warning. InstalledAppTests checks the
// actual onboarding controls using accessibility on the same simulator.
let display = CommandLine.arguments.count == 3 && CommandLine.arguments.last == "--display"
guard CommandLine.arguments.count == 2 || display else {
    fputs("Usage: verify-onboarding-screenshot.swift screenshot.png\n", stderr)
    exit(2)
}
let request = VNRecognizeTextRequest()
request.recognitionLevel = .accurate
request.recognitionLanguages = ["en-US"]
request.usesLanguageCorrection = false
try VNImageRequestHandler(url: URL(fileURLWithPath: CommandLine.arguments[1])).perform([request])
let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
let text = lines.joined(separator: " ").uppercased()
print("Fresh-launch visible text: " + lines.joined(separator: " | "))
let compact = text.filter { $0.isLetter }
// simctl io reads the display on some iOS runtimes, including the content
// excluded from XCUIScreen captures. Only that explicit display probe may
// show the agreement. The separate protected capture always runs strict OCR.
if display && compact.contains("CONNECTTOTHESIMPLEXNETWORK")
    && compact.contains("READTHENETWORKTERMS") && !compact.contains("CONTINUEPRIVATELY") {
    print("The simulator displays the network agreement before onboarding.")
    exit(0)
}
guard compact.contains("WHATHAPPENSONXAUXATSTAYSONXAUXAT"),
      !compact.contains("SIMPLEX"), !compact.contains("NETWORKTERMS"),
      !compact.contains("ACCEPTANDCONTINUE"), !compact.contains("CONTINUEPRIVATELY") else {
    fputs("The fresh launch capture must show the privacy warning and conceal onboarding.\n", stderr)
    exit(1)
}
print("Fresh simulator launch kept onboarding out of the capture.")
