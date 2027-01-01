import Foundation
import Vision
import Darwin

// Captures should only see the privacy warning. InstalledAppTests checks the
// actual onboarding controls using accessibility on the same simulator.
guard CommandLine.arguments.count == 2 else {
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
guard compact.contains("WHATHAPPENSONXAUXATSTAYSONXAUXAT"),
      !compact.contains("SIMPLEX"), !compact.contains("NETWORKTERMS"),
      !compact.contains("ACCEPTANDCONTINUE"), !compact.contains("CONTINUEPRIVATELY") else {
    fputs("The fresh launch capture must show the privacy warning and conceal onboarding.\n", stderr)
    exit(1)
}
print("Fresh simulator launch kept onboarding out of the capture.")
