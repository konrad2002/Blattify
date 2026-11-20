import SwiftUI

/// Small floating message that dismisses itself after a while or with a tap on "OK".
struct InfoToast: View {
    let title: Text
    let systemImage: String
    var duration: Duration = .seconds(8)
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Label {
                title
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: systemImage)
            }
            .font(.subheadline.weight(.semibold))
            Spacer(minLength: 8)
            Button("OK", action: onDismiss)
                .font(.subheadline.weight(.semibold))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .glassEffect(in: .rect(cornerRadius: 22))
        .padding(.horizontal)
        .task {
            try? await Task.sleep(for: duration)
            if !Task.isCancelled {
                onDismiss()
            }
        }
    }
}

#Preview {
    InfoToast(title: Text("Your plants are now organized in homes."), systemImage: "house") {}
}
