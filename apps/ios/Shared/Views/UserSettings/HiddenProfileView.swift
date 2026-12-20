//
//  ProfilePrivacyView.swift
//  SimpleX (iOS)
//
//  Created by Evgeny on 17/03/2023.
//  Copyright © 2023 SimpleX Chat. All rights reserved.
//

import SwiftUI
import SimpleXChat

struct HiddenProfileView: View {
    @State var user: User
    @Binding var profileHidden: Bool
    @EnvironmentObject private var m: ChatModel
    @EnvironmentObject var theme: AppTheme
    @Environment(\.dismiss) var dismiss: DismissAction
    @State private var hidePassword = ""
    @State private var confirmHidePassword = ""
    @State private var saveErrorAlert = false
    @State private var savePasswordError: String?

    var body: some View {
        NavigationView {
            XauXatSettingsPage {
                XauXatSettingsSection {
                    ProfilePreview(profileOf: user).xauXatSettingsField()
                }
                XauXatSettingsSection {
                    PassphraseField(key: $hidePassword, placeholder: "Password to show", valid: passwordValid, showStrength: true)
                        .xauXatSettingsField()
                    XauXatSettingsDivider()
                    PassphraseField(key: $confirmHidePassword, placeholder: "Confirm password", valid: confirmValid)
                        .xauXatSettingsField()
                    XauXatSettingsDivider()
                    settingsRow("lock", color: theme.colors.secondary) {
                        Button("Save profile password") {
                            let replacementUserId = m.users.first {
                                $0.user.userId != user.userId && !$0.user.hidden
                            }?.user.userId
                            Task {
                                var profileWasHidden = false
                                do {
                                    guard xauXatSetProtectedProfilePassword(user.userId, password: hidePassword) else {
                                        throw RuntimeError("Unable to persist protected profile recovery password")
                                    }
                                    let u = try await apiHideUser(user.userId, viewPwd: hidePassword)
                                    profileWasHidden = true
                                    if user.activeUser, let replacementUserId {
                                        try await changeActiveUserAsync_(replacementUserId, viewPwd: nil)
                                    }
                                    await MainActor.run {
                                        if !user.activeUser { m.updateUser(u) }
                                        dismiss()
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                                            withAnimation { profileHidden = true }
                                        }
                                    }
                                } catch let error {
                                    if !profileWasHidden {
                                        _ = xauXatSetProtectedProfilePassword(user.userId, password: nil)
                                    }
                                    saveErrorAlert = true
                                    savePasswordError = responseError(error)
                                }
                            }
                        }
                        .buttonStyle(XauXatSettingsActionStyle())
                    }
                    .disabled(saveDisabled)
                } header: {
                    Text("Hidden profile password")
                } footer: {
                    Text("To reveal your hidden profile, enter a full password into a search field in **Your chat profiles** page.")
                }
            }
            .navigationTitle("Hide profile")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    XauXatSettingsBackButton { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
        .alert(isPresented: $saveErrorAlert) {
            Alert(
                title: Text("Error saving user password"),
                message: Text(savePasswordError ?? "")
            )
        }
    }

    var passwordValid: Bool { hidePassword == hidePassword.trimmingCharacters(in: .whitespaces) }

    var confirmValid: Bool { confirmHidePassword == "" || hidePassword == confirmHidePassword }

    var saveDisabled: Bool { hidePassword == "" || !passwordValid || confirmHidePassword == "" || !confirmValid }
}

struct ProfilePrivacyView_Previews: PreviewProvider {
    static var previews: some View {
        HiddenProfileView(user: User.sampleData, profileHidden: Binding.constant(false))
    }
}
