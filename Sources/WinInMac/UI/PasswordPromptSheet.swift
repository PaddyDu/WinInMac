import SwiftUI

public struct PasswordPromptSheet: View {
    @Environment(\.dismiss) private var dismiss

    let profile: ConnectionProfile
    let onSubmit: (String, Bool) -> Void
    let onCancel: (() -> Void)?

    @State private var password: String = ""
    @State private var rememberInKeychain: Bool = false
    @State private var hasResolved: Bool = false
    @FocusState private var passwordFocused: Bool

    public init(
        profile: ConnectionProfile,
        onSubmit: @escaping (String, Bool) -> Void,
        onCancel: (() -> Void)? = nil
    ) {
        self.profile = profile
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        _rememberInKeychain = State(initialValue: profile.savePassword)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("输入密码以连接「\(profile.displayName)」")
                    .font(.headline)
                Text("\(profile.username)@\(profile.hostDisplay)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            SecureField("Windows 账户密码", text: $password)
                .textFieldStyle(.roundedBorder)
                .focused($passwordFocused)
                .onSubmit {
                    submitIfNonEmpty()
                }

            Toggle("记住密码到 macOS 钥匙串", isOn: $rememberInKeychain)
                .font(.callout)

            HStack {
                Spacer()
                Button("取消") {
                    guard !hasResolved else { return }
                    hasResolved = true
                    onCancel?()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("连接") {
                    submitIfNonEmpty()
                }
                .buttonStyle(.borderedProminent)
                .disabled(password.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 390)
        .onAppear {
            DispatchQueue.main.async {
                passwordFocused = true
            }
        }
    }

    private func submitIfNonEmpty() {
        guard !hasResolved, !password.isEmpty else { return }
        hasResolved = true
        let entered = password
        let remember = rememberInKeychain
        onSubmit(entered, remember)
        dismiss()
    }
}
