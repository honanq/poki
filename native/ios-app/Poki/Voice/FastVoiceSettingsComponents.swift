import SwiftUI

struct VoiceRowDivider: View {
    var body: some View { Divider().padding(.leading, 56) }
}

struct VoiceWarning: View {
    let title: LocalizedStringKey
    var body: some View {
        Text(title).font(.allo(.caption, .semibold)).foregroundStyle(Tint.amberInk)
            .padding(.horizontal, 10).padding(.vertical, 4).background(Tint.amberSoft, in: .capsule)
    }
}

struct VoiceSettingsRow<Value: View>: View {
    let title: Text
    let symbol: String
    var warns = false
    var neutral = false
    @ViewBuilder var value: Value
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: 12) {
            SettingsIcon(symbol: symbol, warns: warns, neutral: neutral)
            TitleValueLayout(inline: !typeSize.isAccessibilitySize, truncatesValue: false) {
                title.foregroundStyle(Color(.label))
                value.font(.allo(.callout)).foregroundStyle(Color(.secondaryLabel))
                title.fixedSize().hidden().accessibilityHidden(true)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 48)
        .contentShape(.rect)
    }
}
