//
//  ContactConnectionInfo.swift
//  SimpleX (iOS)
//
//  Created by Evgeny on 06/10/2022.
//  Copyright © 2022 SimpleX Chat. All rights reserved.
//

import SwiftUI
import XauXatCore

struct ContactConnectionInfo: View {
    @EnvironmentObject var m: ChatModel
    @EnvironmentObject var theme: AppTheme
    @Environment(\.dismiss) var dismiss: DismissAction
    @State var contactConnection: PendingContactConnection
    @State private var alert: CCInfoAlert?
    @State private var localAlias = ""
    @State private var showIncognitoSheet = false
    @FocusState private var aliasTextFieldFocused: Bool

    enum CCInfoAlert: Identifiable {
        case deleteInvitationAlert
        case error(title: LocalizedStringKey, error: LocalizedStringKey?)

        var id: String {
            switch self {
            case .deleteInvitationAlert: return "deleteInvitationAlert"
            case let .error(title, _): return "error \(title)"
            }
        }
    }

    var body: some View {
        NavigationView {
            let v = XauXatSettingsList {
                Group {
                    Text(contactConnection.initiated ? "You invited a contact" : "You accepted connection")
                        .font(.largeTitle)
                        .bold()
                        .padding(.bottom)

                    Text(contactConnectionText(contactConnection))
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                .onTapGesture { aliasTextFieldFocused = false }

                Section {
                    if contactConnection.groupLinkId == nil {
                        settingsRow("pencil", color: theme.colors.secondary) {
                            TextField("Set contact name…", text: $localAlias)
                                .autocapitalization(.none)
                                .autocorrectionDisabled(true)
                                .focused($aliasTextFieldFocused)
                                .submitLabel(.done)
                                .onSubmit(setConnectionAlias)
                        }
                        .onTapGesture { aliasTextFieldFocused = true }
                    }

                    if contactConnection.initiated,
                       let connLinkInv = contactConnection.connLinkInv {
                        let policy = xauXatObserveContactInvitePolicy(connectionId: contactConnection.pccConnId)
                        let policies = invitePolicies(policy)
                        let used = policies.filter { $0.state == .used }.count
                        let status = xauXatPendingContactInviteStatus(policies)
                        infoRow("Invite status", NSLocalizedString(status, comment: "invite status"))
                        if let policy {
                            if let expiresAt = policy.expiresAt {
                                infoRow("Expires", expiresAt.formatted(date: .abbreviated, time: .shortened))
                            }
                            if let maximumUses = policy.maxUses {
                                infoRow("Used", "\(used)/\(maximumUses)")
                                infoRow("Remaining", "\(max(0, maximumUses - used))")
                            }
                            infoRow("Messages", xauXatPermissionText(policy.permissions?.messages))
                            infoRow("Audio calls", xauXatPermissionText(policy.permissions?.calls))
                        }
                        if policies.isEmpty || policies.contains(where: { $0.state == .active }) {
                            let links = inviteConnectionLinks(policy, fallback: connLinkInv)
                            if let shareLink = xauXatContactInviteShareLink(links, short: true, policy: policy) {
                                QRCode(uri: shareLink, withLogo: false)
                                    .id("xauxat-invitation-qrcode-\(shareLink)")
                                Text("Tap the QR code to share its image.")
                                    .font(.footnote)
                                    .foregroundColor(theme.colors.secondary)
                                if policy?.inviteLock != nil {
                                    Text("This QR code requires the original invite code. If you lost it, revoke the invitation and create another.")
                                        .font(.footnote)
                                }
                                incognitoEnabled()
                            } else {
                                Text("Invitation QR code unavailable")
                            }
                        }
                        oneTimeLinkLearnMoreButton()
                    } else {
                        incognitoEnabled()
                        oneTimeLinkLearnMoreButton()
                    }
                } footer: {
                    sharedProfileInfo(contactConnection.incognito)
                        .foregroundColor(theme.colors.secondary)
                }

                Section {
                    Button(role: .destructive) {
                        alert = .deleteInvitationAlert
                    } label: {
                        Label(deletionLabel, systemImage: "trash")
                            .foregroundColor(Color.red)
                    }
                }
            }
            .modifier(ThemedBackground(grouped: true))
            if #available(iOS 16, *) {
                v
            } else {
                // navigationBarHidden is added conditionally,
                // because the view jumps in iOS 17 if this is added,
                // and on iOS 16+ it is hidden without it.
                v.navigationBarHidden(true)
            }
        }
        .alert(item: $alert) { _alert in
            switch _alert {
            case .deleteInvitationAlert:
                return deleteContactConnectionAlert(contactConnection, success: { dismiss() })
            case let .error(title, error): return mkAlert(title: title, message: error)
            }
        }
        .onAppear {
            localAlias = contactConnection.localAlias
        }
        .onDisappear(perform: setConnectionAlias)
    }

    private func setConnectionAlias() {
        if localAlias == contactConnection.localAlias {
            aliasTextFieldFocused = false
            return
        }
        Task {
            let prevAlias = contactConnection.localAlias
            contactConnection.localAlias = localAlias
            do {
                if let conn = try await apiSetConnectionAlias(connId: contactConnection.pccConnId, localAlias: localAlias) {
                    await MainActor.run {
                        contactConnection = conn
                        m.updateContactConnection(conn)
                        dismiss()
                    }
                }
            } catch {
                logger.error("setContactAlias error: \(responseError(error))")
                contactConnection.localAlias = prevAlias
            }
        }
    }

    private var deletionLabel: LocalizedStringKey {
        guard contactConnection.initiated else { return "Delete connection" }
        let policy = xauXatObserveContactInvitePolicy(connectionId: contactConnection.pccConnId)
        let policies = invitePolicies(policy)
        return policies.isEmpty || policies.contains(where: { $0.state == .active })
            ? "Revoke invite" : "Delete connection"
    }

    private func contactConnectionText(_ contactConnection: PendingContactConnection) -> LocalizedStringKey {
        contactConnection.viaContactUri
        ? (contactConnection.groupLinkId != nil
           ? "You will be connected to group when the group host's device is online, please wait or check later!"
           : "You will be connected when your connection request is accepted, please wait or check later!"
        )
        : "You will be connected when your contact's device is online, please wait or check later!"
    }

    @ViewBuilder private func incognitoEnabled() -> some View {
        if contactConnection.incognito {
            ZStack(alignment: .leading) {
                Image(systemName: "theatermasks.fill")
                    .frame(maxWidth: 24, maxHeight: 24, alignment: .center)
                    .foregroundColor(Color.brown)
                    .font(.system(size: 14))
                HStack(spacing: 6) {
                    Text("Incognito")
                    Image(systemName: "info.circle")
                        .foregroundColor(theme.colors.primary)
                        .font(.system(size: 14))
                }
                .onTapGesture {
                    showIncognitoSheet = true
                }
                .padding(.leading, 36)
            }
            .sheet(isPresented: $showIncognitoSheet) {
                IncognitoHelp()
            }
        }
    }

    private func invitePolicies(_ policy: XauXatContactInvitePolicy?) -> [XauXatContactInvitePolicy] {
        guard let policy else { return [] }
        guard let bundleId = policy.bundleId else { return [policy] }
        return xauXatContactInviteBundlePolicies(bundleId: bundleId)
    }

    private func inviteConnectionLinks(_ policy: XauXatContactInvitePolicy?, fallback: CreatedConnLink) -> [CreatedConnLink] {
        guard let bundleId = policy?.bundleId else { return [fallback] }
        let policyIds = Set(xauXatContactInviteBundlePolicies(bundleId: bundleId).map(\.connectionId))
        let links = m.chats.compactMap { chat -> CreatedConnLink? in
            guard case let .contactConnection(connection) = chat.chatInfo,
                  policyIds.contains(connection.pccConnId) else { return nil }
            return connection.connLinkInv
        }
        return links.isEmpty ? [fallback] : links
    }
}

private func oneTimeLinkLearnMoreButton() -> some View {
    NavigationLink {
        AddContactLearnMore(showTitle: false)
            .navigationTitle("Invitation QR code")
            .modifier(ThemedBackground())
            .navigationBarTitleDisplayMode(.inline)
    } label: {
        Label("Learn more", systemImage: "info.circle")
    }
}

struct ContactConnectionInfo_Previews: PreviewProvider {
    static var previews: some View {
        ContactConnectionInfo(contactConnection: PendingContactConnection.getSampleData())
    }
}
