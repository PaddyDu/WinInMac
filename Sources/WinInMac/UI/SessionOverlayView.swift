import SwiftUI

@MainActor
public final class SessionWindowUIState: ObservableObject {
    @Published public var isFullScreen: Bool = false
    @Published public var showFullScreenExitHint: Bool = false

    private var hideHintWorkItem: DispatchWorkItem?
    private var isHintHovered: Bool = false

    public init() {}

    public func presentFullScreenExitHint(duration: TimeInterval = 4.0) {
        hideHintWorkItem?.cancel()
        hideHintWorkItem = nil
        showFullScreenExitHint = true
        guard !isHintHovered else { return }
        scheduleHintDismiss(after: duration)
    }

    public func setFullScreenHintHovering(_ hovering: Bool) {
        isHintHovered = hovering
        if hovering {
            hideHintWorkItem?.cancel()
            hideHintWorkItem = nil
        } else if showFullScreenExitHint {
            scheduleHintDismiss(after: 1.2)
        }
    }

    public func dismissFullScreenExitHint() {
        hideHintWorkItem?.cancel()
        hideHintWorkItem = nil
        isHintHovered = false
        showFullScreenExitHint = false
    }

    private func scheduleHintDismiss(after delay: TimeInterval) {
        hideHintWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isHintHovered else { return }
            self.hideHintWorkItem = nil
            self.showFullScreenExitHint = false
        }
        hideHintWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.1, delay), execute: item)
    }
}

private struct InteractiveOverlayRectsKey: PreferenceKey {
    static var defaultValue: [CGRect] = []

    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) {
        value.append(contentsOf: nextValue())
    }
}

public struct SessionOverlayView: View {
    @ObservedObject var controller: RDPSessionController
    @ObservedObject var uiState: SessionWindowUIState
    let onInteractiveRectsChanged: ([CGRect]) -> Void
    let onExitFullScreen: () -> Void
    let onCloseWindow: () -> Void

    public init(
        controller: RDPSessionController,
        uiState: SessionWindowUIState,
        onInteractiveRectsChanged: @escaping ([CGRect]) -> Void = { _ in },
        onExitFullScreen: @escaping () -> Void = {},
        onCloseWindow: @escaping () -> Void
    ) {
        self.controller = controller
        self.uiState = uiState
        self.onInteractiveRectsChanged = onInteractiveRectsChanged
        self.onExitFullScreen = onExitFullScreen
        self.onCloseWindow = onCloseWindow
    }

    public var body: some View {
        ZStack {
            switch controller.sessionState {
            case .connecting:
                statusCard(
                    icon: nil,
                    showSpinner: true,
                    title: "正在连接到 \(controller.profile.displayName)",
                    detail: "\(controller.profile.hostDisplay) · 正在完成 NLA 与 TLS 握手",
                    primaryTitle: nil,
                    primaryAction: nil,
                    secondaryTitle: "取消",
                    secondaryAction: {
                        controller.disconnectUserInitiated()
                        onCloseWindow()
                    }
                )

            case .reconnecting(let attempt, let maxAttempts, let nextRetrySeconds):
                let timingText = nextRetrySeconds > 0
                    ? "将在 \(nextRetrySeconds) 秒后自动重试"
                    : "正在尝试接回原 Windows 会话"
                statusCard(
                    icon: nil,
                    showSpinner: true,
                    title: "连接中断，正在重连 (\(attempt)/\(maxAttempts))",
                    detail: timingText,
                    primaryTitle: "立即重试",
                    primaryAction: { controller.reconnectNow() },
                    secondaryTitle: "取消",
                    secondaryAction: {
                        controller.cancelReconnect()
                        onCloseWindow()
                    }
                )

            case .cannotRecover(let reason):
                statusCard(
                    icon: "exclamationmark.triangle.fill",
                    iconColor: .orange,
                    showSpinner: false,
                    title: "无法恢复原会话",
                    detail: reason,
                    primaryTitle: "新建连接",
                    primaryAction: { controller.startFreshConnection() },
                    secondaryTitle: "关闭窗口",
                    secondaryAction: onCloseWindow
                )

            case .failed(let message):
                statusCard(
                    icon: "xmark.octagon.fill",
                    iconColor: .red,
                    showSpinner: false,
                    title: "连接失败",
                    detail: message,
                    primaryTitle: controller.lastFailureWasAuth ? "重新输入密码" : "重试",
                    primaryAction: {
                        if controller.lastFailureWasAuth {
                            controller.showingPasswordReentry = true
                        } else {
                            controller.startFreshConnection()
                        }
                    },
                    secondaryTitle: "关闭窗口",
                    secondaryAction: onCloseWindow
                )

            case .disconnected:
                statusCard(
                    icon: "bolt.slash",
                    iconColor: .secondary,
                    showSpinner: false,
                    title: "已断开连接",
                    detail: "Windows 远端会话保持运行（未注销）。",
                    primaryTitle: "重新连接",
                    primaryAction: { controller.reconnectNow() },
                    secondaryTitle: "关闭窗口",
                    secondaryAction: onCloseWindow
                )

            case .connected(let displayMode, let notice):
                connectedHud(displayMode: displayMode, notice: notice)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .coordinateSpace(name: "SessionOverlayRoot")
        .onPreferenceChange(InteractiveOverlayRectsKey.self) { rects in
            onInteractiveRectsChanged(rects)
        }
        .sheet(
            item: $controller.pendingCertificateChallenge,
            onDismiss: { controller.cancelPendingCertificateChallengeIfNeeded() }
        ) { challenge in
            CertificateTrustSheet(
                challenge: challenge,
                onTrust: { controller.resolveCertificateChallenge(trustAndSave: true) },
                onCancel: { controller.resolveCertificateChallenge(trustAndSave: false) }
            )
        }
        .background(
            Color.clear
                .sheet(isPresented: $controller.showingPasswordReentry) {
                    PasswordPromptSheet(profile: controller.profile) { enteredPassword, shouldSave in
                        controller.updatePasswordAndReconnect(enteredPassword, saveToKeychain: shouldSave)
                    }
                }
        )
    }

    @ViewBuilder
    private func connectedHud(displayMode: DisplayMode, notice: SessionNotice?) -> some View {
        VStack(spacing: 10) {
            if displayMode == .scaledFallback || !controller.profile.clipboardEnabled {
                HStack(spacing: 8) {
                    Spacer()
                    if displayMode == .scaledFallback {
                        pillBadge(
                            icon: "arrow.up.left.and.arrow.down.right",
                            text: "缩放显示"
                        )
                    }
                    if !controller.profile.clipboardEnabled {
                        pillBadge(
                            icon: "doc.on.clipboard",
                            text: "剪贴板已关"
                        )
                    }
                }
                .padding(.top, 12)
                .padding(.trailing, 14)
            }

            if uiState.showFullScreenExitHint {
                fullScreenExitHintPill
                    .padding(.top, (displayMode == .scaledFallback || !controller.profile.clipboardEnabled) ? 0 : 14)
                    .background(interactiveRectReporter)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if let transferStatus = controller.clipboardTransferStatus {
                HStack(spacing: 8) {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(transferStatus)
                        .font(.callout.weight(.medium))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            if let stallReason = controller.clipboardHealthState.stallReason,
               controller.profile.clipboardEnabled,
               !controller.clipboardStallBannerDismissed {
                clipboardStallBanner(reason: stallReason)
                    .padding(.horizontal, 16)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if let notice {
                noticeBanner(for: notice)
                    .padding(.horizontal, 16)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            Spacer()
        }
        .animation(.easeOut(duration: 0.2), value: notice)
        .animation(.easeOut(duration: 0.2), value: controller.clipboardHealthState)
        .animation(.easeOut(duration: 0.22), value: uiState.showFullScreenExitHint)
    }

    private var interactiveRectReporter: some View {
        GeometryReader { proxy in
            Color.clear.preference(
                key: InteractiveOverlayRectsKey.self,
                value: [proxy.frame(in: .named("SessionOverlayRoot"))]
            )
        }
    }

    @ViewBuilder
    private func noticeBanner(for notice: SessionNotice) -> some View {
        switch notice {
        case .restoredOriginalSession:
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("已恢复原会话")
                    .font(.callout.weight(.medium))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
            .allowsHitTesting(false)

        case .connectedNewSessionWarning:
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("已连接到新会话，原会话可能已结束或主机已重启。")
                    .font(.callout)
                Button("知道了") {
                    controller.dismissNotice()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .background(interactiveRectReporter)
            .shadow(color: .black.opacity(0.28), radius: 10, y: 4)

        case .remoteDisplayScaleFallback:
            HStack(spacing: 10) {
                Image(systemName: "display")
                    .foregroundStyle(.secondary)
                Text("远端不支持或拒绝动态分辨率，当前保持比例缩放显示。")
                    .font(.callout)
                Button("关闭") {
                    controller.dismissNotice()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .background(interactiveRectReporter)
            .shadow(color: .black.opacity(0.24), radius: 8, y: 3)
        }
    }

    private var fullScreenExitHintPill: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.right.and.arrow.up.left")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Text("按 ⌃⌘F 或将鼠标移至屏幕顶部退出全屏")
                .font(.callout.weight(.medium))
            Button("退出全屏") {
                uiState.dismissFullScreenExitHint()
                onExitFullScreen()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
        .onHover { hovering in
            uiState.setFullScreenHintHovering(hovering)
        }
    }

    private func clipboardStallBanner(reason: ClipboardStallReason) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(reason.userFacingSummary)
                    .font(.callout.weight(.medium))
                Spacer(minLength: 8)
                Button("重试同步") {
                    controller.reinitializeClipboardChannel()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("重新连接") {
                    controller.reconnectNow()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button {
                    controller.dismissClipboardStallBanner()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("暂时隐藏此提示")
            }

            Text("如重连后仍无法同步，请在 Windows 中重启 rdpclip.exe：taskkill /f /im rdpclip.exe && start rdpclip.exe")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: 640)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.75)
        )
        .background(interactiveRectReporter)
        .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
    }

    private func pillBadge(icon: String, text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2)
            Text(text)
                .font(.caption.weight(.medium))
        }
        .foregroundStyle(.white.opacity(0.92))
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.55), in: Capsule())
        .overlay(
            Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
        )
        .allowsHitTesting(false)
    }

    private func statusCard(
        icon: String?,
        iconColor: Color = .primary,
        showSpinner: Bool,
        title: String,
        detail: String,
        primaryTitle: String?,
        primaryAction: (() -> Void)?,
        secondaryTitle: String,
        secondaryAction: @escaping () -> Void
    ) -> some View {
        ZStack {
            Color.black.opacity(0.55)
                .ignoresSafeArea()

            VStack(spacing: 14) {
                if showSpinner {
                    ProgressView()
                        .controlSize(.large)
                } else if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 32))
                        .foregroundStyle(iconColor)
                }

                VStack(spacing: 6) {
                    Text(title)
                        .font(.headline)
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                }

                HStack(spacing: 10) {
                    Button(secondaryTitle, action: secondaryAction)
                        .buttonStyle(.bordered)
                    if let primaryTitle, let primaryAction {
                        Button(primaryTitle, action: primaryAction)
                            .buttonStyle(.borderedProminent)
                    }
                }
                .padding(.top, 4)
            }
            .padding(24)
            .frame(minWidth: 360, maxWidth: 440)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
        }
    }
}
