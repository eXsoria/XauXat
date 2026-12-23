//
//  PasscodeView.swift
//  SimpleX (iOS)
//
//  Created by Evgeny on 11/04/2023.
//  Copyright © 2023 SimpleX Chat. All rights reserved.
//
// Spec: spec/architecture.md

import SwiftUI
import XauXatCore

struct PasscodeView: View {
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(XauXatPINKeypadSession.shufflePreferenceKey) private var shufflePIN = false
    @State private var keypadSession = XauXatPINKeypadSession()
    private var palette: XauXatPalette { XauXatPalette(colorScheme) }
    @Binding var passcode: String
    var title: LocalizedStringKey
    var reason: String? = nil
    var submitLabel: LocalizedStringKey
    var submitEnabled: ((String) -> Bool)?
    var showsSubmitButton = true
    var expectedPasscodeLength: Int? = nil
    @Binding var buttonsEnabled: Bool

    var submit: () -> Void
    var cancel: () -> Void

    var body: some View {
        GeometryReader { geometry in
            if geometry.size.width < geometry.size.height * 2 / 3 {
                portraitLayout(geometry)
            } else {
                landscapeLayout(geometry)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.background.ignoresSafeArea())
        .task {
            guard shufflePIN, passcode.isEmpty,
                  await XauXatPlusConfiguration.hasVerifiedMembership(),
                  !Task.isCancelled, shufflePIN, passcode.isEmpty else { return }
            keypadSession.prepareShuffle()
        }
    }

    private var keypadPasscode: Binding<String> {
        Binding(get: { passcode }, set: { next in
            keypadSession.beginTyping()
            passcode = next
        })
    }

    private func portraitLayout(_ geometry: GeometryProxy) -> some View {
        VStack(spacing: 0) {
            heading
                .padding(.top, 32)

            passcodeIndicators
                .padding(.top, 30)

            Spacer(minLength: 28)

            PasscodeEntry(
                width: min(geometry.size.width - 40, 390),
                height: min(geometry.size.height * 0.52, 375),
                password: keypadPasscode,
                layout: .portrait,
                showsIndicators: false,
                buttonsEnabled: buttonsEnabled,
                cancel: cancel,
                digitOrder: keypadSession.digits
            )

            Spacer(minLength: 16)

            if showsSubmitButton {
                submitAction
                    .padding(.bottom, 20)
            }
        }
        .padding(.horizontal, 20)
    }

    private func landscapeLayout(_ geometry: GeometryProxy) -> some View {
        HStack(spacing: 28) {
            VStack(spacing: 24) {
                heading
                passcodeIndicators
                actions
            }
            .frame(maxWidth: geometry.size.width * 0.34)

            PasscodeEntry(
                width: geometry.size.width * 0.58,
                height: geometry.size.height - 28,
                password: keypadPasscode,
                layout: .landscape,
                expectedPasscodeLength: nil,
                showsIndicators: false,
                buttonsEnabled: buttonsEnabled,
                digitOrder: keypadSession.digits
            )
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 14)
    }

    private var heading: some View {
        VStack(spacing: 8) {
            Text(title)
                .foregroundStyle(palette.ink)
                .font(.system(.title2, design: .rounded).weight(.semibold))
                .multilineTextAlignment(.center)
            if let reason, !reason.isEmpty {
                Text(reason)
                    .font(.subheadline)
                    .foregroundColor(palette.muted)
                    .multilineTextAlignment(.center)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var passcodeIndicators: some View {
        PasscodeIndicators(passwordLength: passcode.count, expectedLength: expectedPasscodeLength)
    }

    private var actions: some View {
        HStack(spacing: 36) {
            Button("Cancel", action: cancel)
                .disabled(!buttonsEnabled)

            if showsSubmitButton {
                Button(submitLabel, action: submit)
                    .font(.body.weight(.semibold))
                    .disabled(submitEnabled?(passcode) == false || passcode.count < 4 || !buttonsEnabled)
            }
        }
        .font(.body)
        .buttonStyle(.plain)
        .foregroundColor(palette.ink)
        .frame(minHeight: 44)
    }

    private var submitAction: some View {
        Button(submitLabel, action: submit)
            .font(.body.weight(.semibold))
            .buttonStyle(.plain)
            .foregroundColor(palette.ink)
            .frame(minHeight: 44)
            .disabled(submitEnabled?(passcode) == false || passcode.count < 4 || !buttonsEnabled)
    }
}

struct PasscodeIndicators: View {
    let passwordLength: Int
    let expectedLength: Int?

    var body: some View {
        if indicatorCount <= 8 {
            HStack(spacing: 15) {
                ForEach(0..<indicatorCount, id: \.self) { index in
                    Circle()
                        .fill(index < passwordLength ? Color.primary : Color.clear)
                        .overlay {
                            Circle().stroke(Color.primary.opacity(0.7), lineWidth: 1.5)
                        }
                        .frame(width: 12, height: 12)
                }
            }
            .frame(height: 20)
            .accessibilityLabel("Passcode")
            .accessibilityValue("\(passwordLength) digits entered")
        } else {
            Text(String(repeating: "●", count: passwordLength))
                .font(.system(.body, design: .rounded))
                .tracking(7)
                .frame(height: 20)
                .accessibilityLabel("Passcode")
                .accessibilityValue("\(passwordLength) digits entered")
        }
    }

    private var indicatorCount: Int {
        max(expectedLength ?? max(passwordLength, 6), 4)
    }
}

struct PasscodeViewView_Previews: PreviewProvider {
    static var previews: some View {
        PasscodeView(
            passcode: Binding.constant("12"),
            title: "Enter Passcode",
            reason: "Unlock app",
            submitLabel: "Submit",
            showsSubmitButton: false,
            expectedPasscodeLength: 6,
            buttonsEnabled: Binding.constant(true),
            submit: {},
            cancel: {}
        )
    }
}
