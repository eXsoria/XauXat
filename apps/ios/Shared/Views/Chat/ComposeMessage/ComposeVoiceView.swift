//
//  ComposeVoiceView.swift
//  SimpleX (iOS)
//
//  Created by JRoberts on 21.11.2022.
//  Copyright © 2022 SimpleX Chat. All rights reserved.
//

import SwiftUI
import XauXatCore

enum VoiceMessagePlaybackState {
    case noPlayback
    case playing
    case paused
}

func voiceMessageTime(_ time: TimeInterval) -> String {
    durationText(Int(time))
}

func voiceMessageTime_(_ time: TimeInterval?) -> String {
    durationText(Int(time ?? 0))
}

/// A voice filter's name. Stealth has the XauXat mask before it, as tall as its
/// capital letters at the given text size.
struct XauXatVoicePresetName: View {
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric private var maskHeight: CGFloat
    private let preset: XauXatVoiceMaskPreset

    init(_ preset: XauXatVoiceMaskPreset, size: CGFloat = 14, relativeTo style: Font.TextStyle = .subheadline) {
        self.preset = preset
        _maskHeight = ScaledMetric(wrappedValue: UIFont.systemFont(ofSize: size).capHeight, relativeTo: style)
    }

    var body: some View {
        HStack(spacing: maskHeight * 0.5) {
            if preset == .stealth {
                Image("xauxat-mask")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(height: maskHeight)
                    .foregroundColor(xauXatChampagne(colorScheme))
                    .accessibilityHidden(true)
            }
            Text(preset.name)
        }
    }
}

struct ComposeVoiceView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject var chatModel: ChatModel
    @EnvironmentObject var theme: AppTheme
    @EnvironmentObject private var plusEntitlements: XauXatPlusEntitlements
    var recordingFileName: String
    @Binding var recordingTime: TimeInterval?
    @Binding var recordingState: VoiceMessageRecordingState
    @Binding var maskingState: VoiceMaskingState
    var recordingLevels: [CGFloat] = []
    var resumeRecording: (() -> Void)? = nil
    var listenOnce: Binding<Bool>? = nil
    var sendPausedRecording: (() -> Void)? = nil
    let applyVoiceMask: (XauXatVoiceMaskPreset, Bool) -> Void
    let cancelVoiceMessage: ((String) -> Void)
    let cancelEnabled: Bool

    @Binding var stopPlayback: Bool // value is not taken into account, only the fact it switches
    @State private var audioPlayer: AudioPlayer?
    @State private var playbackState: VoiceMessagePlaybackState = .noPlayback
    @State private var playbackTime: TimeInterval?
    @State private var showMaskPicker = false
    @ScaledMetric(relativeTo: .body) private var timeLabelSize: CGFloat = 17

    var body: some View {
        VStack(spacing: 0) {
            if recordingState != .finished {
                recordingMode()
                    .frame(height: 55)
            } else {
                if resumeRecording != nil {
                    HStack {
                        Text("Paused").foregroundColor(theme.colors.secondary)
                        Spacer()
                        if maskingState == .available {
                            Button(action: openMaskPicker) {
                                Label("Try voice filters", systemImage: "waveform")
                                    .frame(minHeight: 36)
                            }
                            .accessibilityIdentifier("voice.paused.filters")
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14)
                }
                playbackMode()
                if resumeRecording == nil { maskingMode() }
            }
        }
        .padding(.vertical, 6)
        .background(xauXatChampagne(colorScheme).opacity(0.10))
        .tint(xauXatChampagne(colorScheme))
        .frame(minHeight: 54)
        .frame(maxWidth: .infinity)
        .sheet(isPresented: $showMaskPicker) {
            XauXatVoiceMaskPickerView(
                recordingURL: getAppFilePath(recordingFileName),
                initialPreset: preferredPreset,
                onApply: applyVoiceMask
            )
        }
    }

    private func openMaskPicker() {
        audioPlayer?.stop()
        audioPlayer = nil
        playbackTime = nil
        playbackState = .noPlayback
        chatModel.stopPreviousRecPlay = nil
        showMaskPicker = true
    }

    @ViewBuilder private func maskingMode() -> some View {
        switch maskingState {
        case .unavailable:
            EmptyView()
        case .available:
            Button(action: openMaskPicker) {
                HStack(spacing: 8) {
                    Image(systemName: "waveform.badge.shield.lefthalf.filled")
                    Text("Mask voice")
                        .fontWeight(.medium)
                    Spacer()
                    XauXatVoicePresetName(preferredPreset, size: 17, relativeTo: .body)
                        .foregroundColor(theme.colors.secondary)
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 38)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundColor(xauXatChampagne(colorScheme))
            .accessibilityHint("Opens local voice transformations and previews.")
        case .processing:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Masking voice on this device…")
                    .foregroundColor(theme.colors.secondary)
                Spacer()
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 38)
        case let .applied(preset):
            HStack(spacing: 8) {
                Image(systemName: "checkmark.shield.fill")
                Text("Voice masked")
                    .fontWeight(.medium)
                Spacer()
                XauXatVoicePresetName(preset, size: 17, relativeTo: .body)
                    .foregroundColor(theme.colors.secondary)
            }
            .foregroundColor(xauXatChampagne(colorScheme))
            .padding(.horizontal, 12)
            .frame(minHeight: 38)
            .accessibilityElement(children: .combine)
        }
    }

    private var preferredPreset: XauXatVoiceMaskPreset {
        guard let rawValue = UserDefaults.standard.string(forKey: XauXatVoiceMaskPreset.defaultPreferenceKey),
              let preset = XauXatVoiceMaskPreset(rawValue: rawValue),
              !preset.requiresPlus || plusEntitlements.isAuthorized(for: .advancedVoiceMasking) else {
            return .veil
        }
        return preset
    }

    private func recordingMode() -> some View {
        ZStack {
            HStack(alignment: .center, spacing: 8) {
                playPauseIcon("play.fill", Color(uiColor: .tertiaryLabel))
                Text(voiceMessageTime_(recordingTime))
                Spacer()
                if cancelEnabled {
                    cancelButton()
                }
            }
            .padding(.trailing, 12)
            .padding(.top, 4)

            ProgressBar(length: MAX_VOICE_MESSAGE_LENGTH, progress: $recordingTime)
        }
    }

    private func playbackMode() -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                switch playbackState {
                case .noPlayback:
                    Button {
                        startPlayback()
                    } label: {
                        playPauseIcon("play.fill", xauXatChampagne(colorScheme))
                    }
                    .accessibilityLabel("Play recording")
                    .accessibilityIdentifier("voice.play")
                    timeLabel(recordingTime)
                case .playing:
                    Button {
                        audioPlayer?.pause()
                        playbackState = .paused
                    } label: {
                        playPauseIcon("pause.fill", xauXatChampagne(colorScheme))
                    }
                    .accessibilityLabel("Pause playback")
                    .accessibilityIdentifier("voice.play")
                    timeLabel(playbackTime)
                case .paused:
                    Button {
                        audioPlayer?.play()
                        playbackState = .playing
                    } label: {
                        playPauseIcon("play.fill", xauXatChampagne(colorScheme))
                    }
                    .accessibilityLabel("Play recording")
                    .accessibilityIdentifier("voice.play")
                    timeLabel(playbackTime)
                }
                VoiceRecordingWaveform(levels: recordingLevels)
                if let listenOnce, maskingState != .processing {
                    VoiceListenOnceButton(selection: listenOnce, color: xauXatChampagne(colorScheme))
                }
                if sendPausedRecording == nil {
                    if let resumeRecording { resumeButton(resumeRecording) }
                    if cancelEnabled { cancelButton() }
                }
            }
            .padding(.trailing, 8)
            .padding(.top, 4)

            if let recordingLength = recordingTime, recordingLength > 0 {
                SliderBar(length: recordingLength, progress: $playbackTime, seek: { audioPlayer?.seek($0) })
                    .padding(.horizontal, 12)
                    .frame(height: 24)
                    .accessibilityLabel("Recording position")
            }
            if let resumeRecording, let sendPausedRecording {
                HStack(spacing: 8) {
                    if cancelEnabled { cancelButton() }
                    Spacer(minLength: 0)
                    resumeButton(resumeRecording)
                    Spacer(minLength: 0)
                    Button(action: sendPausedRecording) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 33))
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Send recording")
                    .accessibilityIdentifier("voice.send")
                }
                .padding(.horizontal, 8)
            }
        }
        .onChange(of: stopPlayback) { _ in
            audioPlayer?.stop()
            playbackState = .noPlayback
            playbackTime = 0
        }
        .onDisappear {
            audioPlayer?.stop()
        }
        .onChange(of: chatModel.stopPreviousRecPlay) { source in
            if source != getAppFilePath(recordingFileName) {
                audioPlayer?.stop()
                playbackState = .noPlayback
                playbackTime = TimeInterval(0)
            }
        }
    }

    private func playPauseIcon(_ image: String, _ color: Color) -> some View {
        Image(systemName: image)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: 20, height: 20)
            .foregroundColor(color)
            .frame(width: 44, height: 44)
    }

    private func timeLabel(_ time: TimeInterval?) -> some View {
        Text(voiceMessageTime_(time))
            .font(.system(size: min(timeLabelSize, 28), weight: .regular, design: .monospaced))
            .fixedSize()
    }

    private func resumeButton(_ resumeRecording: @escaping () -> Void) -> some View {
        Button {
            audioPlayer?.stop()
            playbackState = .noPlayback
            playbackTime = nil
            resumeRecording()
        } label: {
            Label("Resume", systemImage: "mic.fill")
                .font(.callout.weight(.semibold))
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
        }
        .accessibilityLabel("Resume recording")
        .accessibilityIdentifier("voice.resume")
    }

    private func cancelButton() -> some View {
        Button {
            audioPlayer?.stop()
            cancelVoiceMessage(recordingFileName)
        } label: {
            Image(systemName: "trash")
                .font(.system(size: 20))
                .frame(width: 44, height: 44)
        }
        .tint(xauXatChampagne(colorScheme))
        .accessibilityLabel("Delete recording")
        .accessibilityIdentifier("voice.delete")
    }

    struct SliderBar: View {
        @Environment(\.colorScheme) private var colorScheme
        var length: TimeInterval
        @Binding var progress: TimeInterval?
        var seek: (TimeInterval) -> Void

        var body: some View {
            Slider(value: Binding(get: { progress ?? TimeInterval(0) }, set: { seek($0) }), in: 0 ... length)
                .frame(maxWidth: .infinity)
                .frame(height: 4)
                .tint(xauXatChampagne(colorScheme))
        }
    }

    private struct ProgressBar: View {
        @Environment(\.colorScheme) private var colorScheme
        var length: TimeInterval
        @Binding var progress: TimeInterval?

        var body: some View {
            GeometryReader { geometry in
                ZStack {
                    Rectangle()
                        .fill(xauXatChampagne(colorScheme))
                        .frame(width: min(CGFloat((progress ?? TimeInterval(0)) / length) * geometry.size.width, geometry.size.width), height: 4)
                        .animation(.linear, value: progress)
                }
                .frame(height: 4)
            }
        }
    }

    private func startPlayback() {
        chatModel.stopPreviousRecPlay = getAppFilePath(recordingFileName)
        audioPlayer = AudioPlayer(
            onTimer: { playbackTime = $0 },
            onFinishPlayback: {
                playbackState = .noPlayback
                playbackTime = recordingTime // animate progress bar to the end
            }
        )
        audioPlayer?.start(fileSource: CryptoFile.plain(recordingFileName), at: playbackTime)
        playbackState = .playing
    }
}

private struct XauXatVoiceMaskPickerView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var plusEntitlements: XauXatPlusEntitlements
    let recordingURL: URL
    let onApply: (XauXatVoiceMaskPreset, Bool) -> Void

    @State private var selected: XauXatVoiceMaskPreset
    @State private var rememberSelection = false
    @StateObject private var preview = XauXatVoicePreview()
    @AppStorage("xauxatVoiceNoteAmbience") private var ambience = XauXatCallAmbience.off
    @State private var showPlus = false

    init(
        recordingURL: URL,
        initialPreset: XauXatVoiceMaskPreset,
        onApply: @escaping (XauXatVoiceMaskPreset, Bool) -> Void
    ) {
        self.recordingURL = recordingURL
        self.onApply = onApply
        _selected = State(initialValue: initialPreset)
    }

    var body: some View {
        NavigationView {
            XauXatSettingsList(isForm: true) {
                Section {
                    Button {
                        preview.toggle(recordingURL, effect: .original)
                    } label: {
                        Label(preview.active == .original ? "Stop preview" : "Listen to original",
                              systemImage: preview.active == .original ? "stop.fill" : "play.fill")
                    }
                    .accessibilityIdentifier("voice.recording.original")
                }
                Section {
                    ForEach(XauXatVoiceMaskPreset.allCases) { preset in
                        presetRow(preset)
                    }
                } header: {
                    Text("Choose a voice")
                } footer: {
                    Text("Previews are rendered and played only on this device. Veil is included with Free.")
                }

                Section {
                    Toggle("Use this preset next time", isOn: $rememberSelection)
                } footer: {
                    Text("Your choice is saved only when this is enabled. Audio previews are never kept.")
                }
            }
            .navigationTitle("Voice masking")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        guard canUse(selected) else {
                            showPlus = true
                            return
                        }
                        preview.stop()
                        onApply(selected, rememberSelection)
                        dismiss()
                    }
                }
            }
        }
        .tint(xauXatChampagne(colorScheme))
        .sheet(isPresented: $showPlus) {
            NavigationView {
                XauXatPlusView()
                    .navigationTitle("XauXat Plus")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showPlus = false }
                        }
                    }
            }
        }
        .onChange(of: showPlus) { if $0 { preview.stop() } }
        .modifier(VoicePreviewLifecycle(preview: preview))
    }

    private func presetRow(_ preset: XauXatVoiceMaskPreset) -> some View {
        HStack(spacing: 12) {
            Button {
                guard canUse(preset) else {
                    showPlus = true
                    return
                }
                preview.stop()
                selected = preset
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        XauXatVoicePresetName(preset)
                            .foregroundColor(.primary)
                        if preset.requiresPlus {
                            Text("Plus")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    Text(preset.detail)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("voice.recording.preset.\(preset.rawValue)")

            if !canUse(preset) {
                Button { showPlus = true } label: {
                    Image(systemName: "lock.fill")
                        .foregroundColor(.secondary)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Unlock \(preset.name) with XauXat Plus")
            } else {
                let active = preview.active == .filtered(preset, ambience)
                Button {
                    selected = preset
                    preview.toggle(recordingURL, effect: .filtered(preset, ambience))
                } label: {
                    Group {
                        if active && preview.rendering { ProgressView() }
                        else { Image(systemName: active ? "stop.fill" : "play.fill") }
                    }
                    .foregroundColor(xauXatChampagne(colorScheme))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(active ? "Stop preview" : "Preview \(preset.name)")
                .accessibilityIdentifier("voice.recording.preview.\(preset.rawValue)")
            }

            Image(systemName: selected == preset ? "checkmark.circle.fill" : "circle")
                .foregroundColor(selected == preset ? xauXatChampagne(colorScheme) : .secondary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 3)
    }

    private func canUse(_ preset: XauXatVoiceMaskPreset) -> Bool {
        !preset.requiresPlus || plusEntitlements.isAuthorized(for: .advancedVoiceMasking)
    }
}

struct ComposeVoiceView_Previews: PreviewProvider {
    static var previews: some View {
        ComposeVoiceView(
            recordingFileName: "voice.m4a",
            recordingTime: Binding.constant(TimeInterval(20)),
            recordingState: Binding.constant(VoiceMessageRecordingState.recording),
            maskingState: Binding.constant(VoiceMaskingState.available),
            applyVoiceMask: { _, _ in },
            cancelVoiceMessage: { _ in },
            cancelEnabled: true,
            stopPlayback: Binding.constant(false)
        )
        .environmentObject(ChatModel())
        .environmentObject(XauXatPlusEntitlements.shared)
    }
}
