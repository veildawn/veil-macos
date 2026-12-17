import SwiftUI
import VeilUI

/// Shared by task launchers. Home embeds the field in the composer's focus ring.
struct ComposerCriteriaField: View {
    @Binding var text: String
    @Binding var expanded: Bool
    let focus: FocusState<Bool>.Binding
    let embedded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("launch.criteria.label")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                Spacer()
                Button {
                    text = ""
                    expanded = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(VeilTheme.tertiaryText)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(text.isEmpty ? "action.close" : "launch.criteria.clear"))
                .help(Text(text.isEmpty ? "action.close" : "launch.criteria.clear"))
            }
            TextField("launch.criteria.placeholder", text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .lineLimit(1...4)
                .focused(focus)
                .onAppear { if expanded { focus.wrappedValue = true } }
                .accessibilityLabel(Text("task.section.criteria"))
        }
        .padding(.horizontal, embedded ? 16 : 12)
        .padding(.vertical, embedded ? 12 : 8)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: embedded ? 0 : 10, style: .continuous))
        .overlay {
            if !embedded { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border) }
        }
        .padding(.horizontal, embedded ? 2 : 0)
    }
}
