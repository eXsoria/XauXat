//
//  AddGroupMembersView.swift
//  SimpleX (iOS)
//
//  Created by JRoberts on 22.07.2022.
//  Copyright © 2022 SimpleX Chat. All rights reserved.
//
// Spec: spec/client/chat-view.md

import SwiftUI
import SimpleXChat

struct AddGroupMembersView: View {
    @Environment(\.dismiss) var dismiss: DismissAction
    var chat: Chat
    var groupInfo: GroupInfo

    var body: some View {
        AddGroupMembersViewCommon(chat: chat, groupInfo: groupInfo, addedMembersCb: { _ in dismiss() })
    }
}

struct AddGroupMembersViewCommon: View {
    @EnvironmentObject var chatModel: ChatModel
    @EnvironmentObject var theme: AppTheme
    @EnvironmentObject var plusEntitlements: XauXatPlusEntitlements
    var chat: Chat
    @State var groupInfo: GroupInfo
    var creatingGroup: Bool = false
    var showFooterCounter: Bool = true
    var addedMembersCb: ((Set<Int64>) -> Void)
    @State private var selectedContacts = Set<Int64>()
    @State private var selectedRole: GroupMemberRole = .member
    @State private var alert: AddGroupMembersAlert?
    @State private var searchText: String = ""
    @State private var groupCapacity: XauXatGroupCapacity?
    @State private var loadingGroupCapacity = true
    @FocusState private var searchFocussed

    private enum AddGroupMembersAlert: Identifiable {
        case prohibitedToInviteIncognito
        case freeLimit
        case error(title: LocalizedStringKey, error: LocalizedStringKey?)

        var id: String {
            switch self {
            case .prohibitedToInviteIncognito: return "prohibitedToInviteIncognito"
            case .freeLimit: return "freeLimit"
            case let .error(title, _): return "error \(title)"
            }
        }
    }

    var body: some View {
        if creatingGroup {
            addGroupMembersView()
                .navigationBarBackButtonHidden()
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button ("Skip") { addedMembersCb(selectedContacts) }
                    }
                }
        } else {
            addGroupMembersView()
        }
    }

    private func addGroupMembersView() -> some View {
        let membersToAdd = filterMembersToAdd(chatModel.groupMembers)
        let remaining = groupCapacity?.remaining ?? 0
        return VStack {
            List {
                ChatInfoToolbar(chat: chat, imageSize: 48)
                .frame(maxWidth: .infinity, alignment: .center)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

                if membersToAdd.isEmpty {
                    if groupInfo.isSharedVault { Text(sharedVaultNotice).font(.callout) }
                    Text("No contacts to add")
                        .foregroundColor(theme.colors.secondary)
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .center)
                        .listRowBackground(Color.clear)
                } else {
                    let count = selectedContacts.count
                    Section {
                        if creatingGroup && !groupInfo.isSharedVault {
                            GroupPreferencesButton(
                                groupInfo: $groupInfo,
                                preferences: groupInfo.fullGroupPreferences,
                                currentPreferences: groupInfo.fullGroupPreferences,
                                creatingGroup: true
                            )
                        }
                        if groupInfo.isSharedVault {
                            Text(sharedVaultNotice).font(.callout)
                        } else {
                            rolePicker()
                        }
                    } footer: {
                        VStack(alignment: .leading, spacing: 5) {
                            if loadingGroupCapacity {
                                if groupInfo.isSharedVault { ProgressView() }
                                else { Text("Checking the XauXat group limit…") }
                            } else if let groupCapacity {
                                Text("\(groupCapacity.occupied) of \(groupCapacity.limit) member spots used")
                                if groupCapacity.isFull {
                                    Text(groupInfo.isSharedVault
                                         ? LocalizedStringKey("This shared vault has reached its member limit.")
                                         : "This group is full on the current plan. Existing members are not affected.")
                                }
                            }
                            if showFooterCounter {
                                if count >= 1 {
                                    HStack {
                                        Button { selectedContacts.removeAll() } label: { Text("Clear").font(.caption) }
                                        Spacer()
                                        Text("\(count) contact(s) selected")
                                    }
                                } else {
                                    Text("No contacts selected")
                                        .frame(maxWidth: .infinity, alignment: .trailing)
                                }
                            }
                        }
                        .foregroundColor(theme.colors.secondary)
                    }

                    Section {
                        searchFieldView(text: $searchText, focussed: $searchFocussed, theme.colors.primary, theme.colors.secondary)
                            .padding(.leading, 2)
                        let s = searchText.trimmingCharacters(in: .whitespaces).localizedLowercase
                        let members = s == "" ? membersToAdd : membersToAdd.filter { $0.chatViewName.localizedLowercase.contains(s) }
                        ForEach(members + [dummyContact]) { contact in
                            if contact.contactId != dummyContact.contactId {
                                contactCheckView(contact)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !membersToAdd.isEmpty {
                XauXatPrimaryButton(
                    label: inviteLabel,
                    enabled: !selectedContacts.isEmpty && !loadingGroupCapacity && selectedContacts.count <= remaining,
                    action: inviteMembers
                )
                .padding(.horizontal, 22)
                .padding(.vertical, 12)
                .background(.regularMaterial)
            }
        }
        .onChange(of: membersToAdd.map(\.apiId)) { ids in
            selectedContacts.formIntersection(ids)
        }
        .alert(item: $alert) { alert in
            switch alert {
            case .prohibitedToInviteIncognito:
                return Alert(
                    title: Text("Can't invite contact!"),
                    message: Text(groupInfo.isSharedVault
                        ? LocalizedStringKey("You can't invite an incognito contact using your main profile.")
                        : "You're trying to invite contact with whom you've shared an incognito profile to the group in which you're using your main profile")
                )
            case .freeLimit:
                if groupInfo.isSharedVault {
                    return Alert(title: Text("This shared vault has reached its member limit."))
                }
                return Alert(
                    title: Text("Group limit reached"),
                    message: Text("This group has reached the \(currentGroupMemberLimit)-member limit for the current plan. Existing members remain in the group.")
                )
            case let .error(title, error):
                return mkAlert(title: title, message: error)
            }
        }
        .onChange(of: selectedContacts) { _ in
            searchFocussed = false
        }
        .task {
            await refreshGroupCapacity()
        }
        .modifier(ThemedBackground(grouped: true))
    }

    // Resolves keyboard losing focus bug in iOS16 and iOS17,
    // when there are no items inside `ForEach(memebers)` loop
    private let dummyContact: Contact = {
        var dummy = Contact.sampleData
        dummy.contactId = -1
        return dummy
    }()

    private var inviteLabel: LocalizedStringKey {
        if groupInfo.isSharedVault { return "Invite to shared vault" }
        return groupInfo.businessChat == nil ? "Invite to group" : "Invite to chat"
    }

    private func inviteMembers() {
        guard let owner = chatModel.currentUser?.userId else { return }
        let scope = xauXatStorageScope()
        let targets = selectedContacts.intersection(filterMembersToAdd(chatModel.groupMembers).map(\.apiId))
        guard !targets.isEmpty else { return }
        let role = selectedRole
        Task { @MainActor in
            do {
                _ = try await apiRequireXauXatGroupCapacity(
                    groupInfo.groupId,
                    adding: targets.count,
                    allowLargeGroup: canUseLargeGroups
                )
                for contactId in targets {
                    let member = try await apiAddMember(
                        groupInfo.groupId,
                        contactId,
                        role,
                        allowLargeGroup: canUseLargeGroups,
                        stillEligible: {
                            owner == chatModel.currentUser?.userId && scope == xauXatStorageScope()
                                && (!groupInfo.isSharedVault || plusEntitlements.isAuthorized(for: .sharedVaults))
                                && filterMembersToAdd(chatModel.groupMembers).contains { $0.apiId == contactId }
                        }
                    )
                    guard owner == chatModel.currentUser?.userId, scope == xauXatStorageScope() else { return }
                    _ = chatModel.upsertGroupMember(groupInfo, member)
                }
                addedMembersCb(targets)
            } catch {
                guard owner == chatModel.currentUser?.userId, scope == xauXatStorageScope() else { return }
                showErrorAlert(error, NSLocalizedString("Error adding member(s)", comment: ""))
            }
        }
    }

    private func rolePicker() -> some View {
        Picker("New member role", selection: $selectedRole) {
            ForEach(GroupMemberRole.supportedRoles.filter({ $0 <= groupInfo.membership.memberRole })) { role in
                Text(role.text(isChannel: groupInfo.isChannel))
            }
        }
        .frame(height: 36)
    }

    private func contactCheckView(_ contact: Contact) -> some View {
        let checked = selectedContacts.contains(contact.apiId)
        let prohibitedToInviteIncognito = !chat.chatInfo.incognito && contact.contactConnIncognito
        var icon: String
        var iconColor: Color
        if prohibitedToInviteIncognito {
            icon = "theatermasks.circle.fill"
            iconColor = Color(uiColor: .tertiaryLabel).asAnotherColorFromSecondary(theme)
        } else {
            if checked {
                icon = "checkmark.circle.fill"
                iconColor = theme.colors.primary
            } else {
                icon = "circle"
                iconColor = Color(uiColor: .tertiaryLabel).asAnotherColorFromSecondary(theme)
            }
        }
        return Button {
            if prohibitedToInviteIncognito {
                alert = .prohibitedToInviteIncognito
            } else {
                if checked {
                    selectedContacts.remove(contact.apiId)
                } else if let groupCapacity, selectedContacts.count >= groupCapacity.remaining {
                    alert = .freeLimit
                } else {
                    selectedContacts.insert(contact.apiId)
                }
            }
        } label: {
            HStack{
                ProfileImage(imageStr: contact.image, size: 30)
                    .padding(.trailing, 2)
                NameWithBadge(
                    Text(ChatInfo.direct(contact: contact).chatViewName)
                        .foregroundColor(prohibitedToInviteIncognito ? theme.colors.secondary : theme.colors.onBackground),
                    contact.active ? contact.profile.localBadge : nil
                )
                .lineLimit(1)
                Spacer()
                Image(systemName: icon)
                    .foregroundColor(iconColor)
            }
        }
    }

    private var canUseLargeGroups: Bool {
        plusEntitlements.isAuthorized(for: .largeGroups)
    }

    private var currentGroupMemberLimit: Int {
        canUseLargeGroups ? XAUXAT_PLUS_GROUP_MEMBER_LIMIT : XAUXAT_FREE_GROUP_MEMBER_LIMIT
    }

    private func refreshGroupCapacity() async {
        do {
            let capacity = try await apiXauXatGroupCapacity(
                groupInfo.groupId,
                allowLargeGroup: canUseLargeGroups
            )
            await MainActor.run {
                groupCapacity = capacity
                loadingGroupCapacity = false
            }
        } catch {
            await MainActor.run {
                loadingGroupCapacity = false
                alert = .error(
                    title: groupInfo.isSharedVault ? "Error adding member(s)" : "Couldn't check group capacity",
                    error: LocalizedStringKey(responseError(error))
                )
            }
        }
    }
}

func searchFieldView(text: Binding<String>, focussed: FocusState<Bool>.Binding, _ onBackgroundColor: Color, _ secondaryColor: Color) -> some View {
    HStack {
        Image(systemName: "magnifyingglass")
            .resizable()
            .scaledToFit()
            .frame(height: 20)
            .padding(.trailing, 10)
        TextField("Search", text: text)
            .focused(focussed)
            .foregroundColor(onBackgroundColor)
            .frame(maxWidth: .infinity)
            .autocorrectionDisabled(true)
        Image(systemName: "xmark.circle.fill")
            .resizable()
            .scaledToFit()
            .opacity(text.wrappedValue == "" ? 0 : 1)
            .frame(height: 20)
            .onTapGesture {
                text.wrappedValue = ""
                focussed.wrappedValue = false
            }
    }
    .foregroundColor(secondaryColor)
    .frame(height: 36)
}

struct AddGroupMembersView_Previews: PreviewProvider {
    static var previews: some View {
        AddGroupMembersView(chat: Chat(chatInfo: ChatInfo.sampleData.group), groupInfo: GroupInfo.sampleData)
    }
}
