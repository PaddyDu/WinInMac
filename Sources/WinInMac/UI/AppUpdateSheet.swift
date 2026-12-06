import AppKit
import SwiftUI

public struct AppUpdateSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var updateManager: AppUpdateManager

    public init(updateManager: AppUpdateManager) {
        self.updateManager = updateManager
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerSection

            Divider()

            contentSection

            footerSection
        }
        .padding(20)
        .frame(width: 450)
        .interactiveDismissDisabled(updateManager.isInstallingUpdate)
    }

    @ViewBuilder
    private var headerSection: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 46, height: 46)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(headerTitle)
                    .font(.headline)
                Text(headerSubtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
    }

    private var headerTitle: String {
        switch updateManager.state {
        case .checking:
            return "正在检查更新"
        case .upToDate:
            return "WinInMac 已是最新版本"
        case .available(let release):
            return "发现新版本 \(release.displayVersion)"
        case .downloading(let release, _, _, _):
            return "正在下载 \(release.displayVersion)"
        case .installing(let release, _):
            return "正在更新到 \(release.displayVersion)"
        case .failed(_, let release):
            return release.map { "更新 \($0.displayVersion) 失败" } ?? "检查更新失败"
        case .idle:
            return "软件更新"
        }
    }

    private var headerSubtitle: String {
        let current = "当前版本 v\(updateManager.currentVersionString)"
        switch updateManager.state {
        case .available(let release), .downloading(let release, _, _, _):
            if let size = release.dmgSizeBytes, size > 0 {
                return "\(current) · 安装包 \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))"
            }
            return current
        default:
            return current
        }
    }

    @ViewBuilder
    private var contentSection: some View {
        switch updateManager.state {
        case .checking:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text("正在从 GitHub Releases 查询最新版本信息…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 8)

        case .upToDate:
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.green)
                Text("当前已运行最新正式版，无需更新。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 8)

        case .available(let release):
            releaseNotesBox(for: release)

        case .downloading(_, let progress, let downloaded, let total):
            VStack(alignment: .leading, spacing: 8) {
                if total > 0 {
                    ProgressView(value: progress)
                } else {
                    ProgressView()
                }
                HStack {
                    Text(downloadProgressLabel(downloaded: downloaded, total: total))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    if total > 0 {
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 6)

        case .installing(_, let stage):
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(stage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 8)

        case .failed(let message, let release):
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .padding(.top, 2)
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let release, !release.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    releaseNotesBox(for: release, maxHeight: 120)
                }
            }

        case .idle:
            Text("点击下方按钮从 GitHub Releases 检查可用更新。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)
        }
    }

    private func releaseNotesBox(for release: AppReleaseInfo, maxHeight: CGFloat = 176) -> some View {
        let trimmedNotes = release.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 6) {
            Text("更新内容")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            ScrollView {
                Text(trimmedNotes.isEmpty ? release.title : trimmedNotes)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(maxHeight: maxHeight)
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
            )
        }
    }

    private func downloadProgressLabel(downloaded: Int64, total: Int64) -> String {
        let dlText = ByteCountFormatter.string(fromByteCount: max(0, downloaded), countStyle: .file)
        if total > 0 {
            let totalText = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            return "\(dlText) / \(totalText)"
        }
        return "已下载 \(dlText)"
    }

    @ViewBuilder
    private var footerSection: some View {
        HStack {
            switch updateManager.state {
            case .available(let release):
                Button("前往 GitHub") {
                    updateManager.openReleasePageInBrowser(release: release)
                }
                Spacer()
                Button("稍后") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(release.dmgDownloadURL != nil ? "立即更新" : "前往下载") {
                    updateManager.installAvailableUpdate()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)

            case .downloading:
                Spacer()
                Button("取消下载") {
                    updateManager.cancelDownload()
                }
                .keyboardShortcut(.cancelAction)

            case .installing:
                Spacer()
                Text("更新完成后将自动重启 WinInMac")
                    .font(.caption)
                    .foregroundStyle(.secondary)

            case .checking:
                Spacer()
                Button("关闭") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

            case .upToDate:
                Spacer()
                Button("重新检查") {
                    updateManager.checkForUpdates(userInitiated: true)
                }
                Button("好") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)

            case .failed(_, let release):
                Button("前往 GitHub") {
                    updateManager.openReleasePageInBrowser(release: release)
                }
                Spacer()
                Button("关闭") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(release != nil ? "重试" : "重新检查") {
                    if release != nil && updateManager.availableUpdate != nil {
                        updateManager.installAvailableUpdate()
                    } else {
                        updateManager.checkForUpdates(userInitiated: true)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)

            case .idle:
                Spacer()
                Button("关闭") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("检查更新") {
                    updateManager.checkForUpdates(userInitiated: true)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
    }
}
