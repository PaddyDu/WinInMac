import SwiftUI

public struct CertificateTrustSheet: View {
    let challenge: CertificateChallenge
    let onTrust: () -> Void
    let onCancel: () -> Void

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: challenge.isMismatch ? "exclamationmark.shield.fill" : "lock.shield")
                    .font(.system(size: 32))
                    .foregroundStyle(challenge.isMismatch ? .red : .accentColor)

                VStack(alignment: .leading, spacing: 3) {
                    Text(challenge.isMismatch ? "证书指纹发生变化，请谨慎核对" : "验证远端主机证书")
                        .font(.headline)
                    Text("\(challenge.host):\(challenge.port)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            if challenge.isMismatch {
                Text("该主机的服务器证书与此前信任的指纹不一致。如果目标电脑近期未重装系统或更换证书，这可能是中间人攻击的信号。")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            } else {
                Text("首次连接到此主机或系统尚未信任该证书，请核对下方 SHA-256 指纹后决定是否信任。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 8) {
                infoRow(label: "通用名称", value: challenge.commonName)
                infoRow(label: "颁发给", value: challenge.subject)
                infoRow(label: "颁发者", value: challenge.issuer)
                infoRow(label: "当前 SHA-256", value: challenge.fingerprint, monospaced: true)
                if let prev = challenge.previousFingerprint, !prev.isEmpty {
                    infoRow(label: "原 SHA-256", value: prev, monospaced: true)
                }
            }
            .padding(12)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))

            HStack {
                Spacer()
                if challenge.isMismatch {
                    Button("仍要信任并连接") {
                        onTrust()
                    }
                    .foregroundStyle(.red)

                    Button("中止连接") {
                        onCancel()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.cancelAction)
                } else {
                    Button("取消") {
                        onCancel()
                    }
                    .keyboardShortcut(.cancelAction)

                    Button("信任并连接") {
                        onTrust()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(22)
        .frame(width: 500)
        .interactiveDismissDisabled(true)
    }

    private func infoRow(label: String, value: String, monospaced: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value.isEmpty ? "—" : value)
                .font(monospaced ? .caption.monospaced() : .callout)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }
}
