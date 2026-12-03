import SwiftUI

/// Shared save flow for sheet editors. `onSave` reports whether the write was
/// committed; `DataStore` refuses writes while iCloud is still syncing, so the
/// sheet must stay open with the user's input instead of dismissing.
@MainActor
func commitSheetSave(
    saving: Binding<Bool>,
    refused: Binding<Bool>,
    dismiss: DismissAction,
    _ operation: @escaping () async -> Bool
) {
    guard !saving.wrappedValue else { return }
    saving.wrappedValue = true
    refused.wrappedValue = false
    Task { @MainActor in
        if await operation() {
            dismiss()
        } else {
            refused.wrappedValue = true
        }
        saving.wrappedValue = false
    }
}

/// Inline message shown in a sheet when its write was refused.
struct SaveRefusedNotice: View {
    var body: some View {
        Label("Couldn't save yet — your changes are kept", systemImage: "exclamationmark.triangle")
            .font(.caption)
            .foregroundColor(.warning)
            .accessibilityElement(children: .combine)
    }
}

extension View {
    /// Pins the refused-save message to the bottom of a sheet's content.
    func saveRefusedNotice(_ show: Bool) -> some View {
        safeAreaInset(edge: .bottom) {
            if show {
                SaveRefusedNotice()
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(.bar)
            }
        }
    }
}
