//
//  CIEventView.swift
//  SimpleX (iOS)
//
//  Created by JRoberts on 20.07.2022.
//  Copyright © 2022 SimpleX Chat. All rights reserved.
//
// Spec: spec/client/chat-view.md

import SwiftUI
import XauXatCore

// Spec: spec/client/chat-view.md#CIEventView
struct CIEventView: View {
    @EnvironmentObject var theme: AppTheme
    var eventText: Text

    var body: some View {
        eventText
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(theme.colors.background.opacity(0.82))
        )
        .textSelection(.disabled)
        .lineLimit(4)
    }
}

// The notice sits on the chat wallpaper, so it needs its own surface to stay readable.
struct E2EEInfoView: View {
    @EnvironmentObject var theme: AppTheme
    var text: Text
    var label: String

    var body: some View {
        text
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(theme.colors.background.opacity(0.82))
            )
            .textSelection(.disabled)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isStaticText)
    }
}

struct CIEventView_Previews: PreviewProvider {
    static var previews: some View {
        CIEventView(eventText: Text("event happened"))
            .environmentObject(AppTheme.shared)
    }
}
