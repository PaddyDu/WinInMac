import Foundation

public enum AIAgentPromptGenerator {
    public static func generate(
        profiles: [ConnectionProfile],
        cliCommand: String = "wininmac"
    ) -> String {
        let hostSection: String
        if profiles.isEmpty {
            hostSection = "- 暂无已保存主机（运行 `\(cliCommand) ls --json` 实时查询，或按需使用 `--host <ip> --user <user>`）"
        } else {
            hostSection = profiles.map { profile in
                let sshDesc = profile.sshEnabled
                    ? "SSH \(profile.effectiveSSHUsername)@\(profile.effectiveSSHHost):\(profile.sshPort)"
                    : "SSH 已禁用"
                let rdpDesc = profile.allowHeadlessRDPFallback ? "允许无头 RDP 回退" : "禁用无头 RDP 回退"
                return "- `\(profile.displayName)` (`\(profile.hostDisplay)`，\(sshDesc)，\(rdpDesc))"
            }.joined(separator: "\n")
        }

        return """
        你现在可以通过本机命令行工具 `\(cliCommand)`（由 WinInMac 提供）直接管理我的远端 Windows 服务器，无需手动打开远程桌面窗口。

        ## 已配置的 Windows 主机
        \(hostSection)

        ## 常用命令规范（优先使用 `--json` 获取结构化结果）
        1. **查看主机与在线状态**：
           - `\(cliCommand) ls --json`：列出所有已配置主机及当前 GUI 活跃会话状态
           - `\(cliCommand) status --json`：检查 WinInMac GUI 与本地 IPC 状态
           - `\(cliCommand) test "<主机名>" --json`：检测 SSH / RDP 连通性与可用传输方式
        2. **执行 PowerShell / cmd（SSH 优先，不可用时自动回退无头 RDP RAIL）**：
           - `\(cliCommand) exec "<主机名>" "<PowerShell命令>" --json`
           - 查询类建议追加 `| ConvertTo-Json -Depth 4`，避免表格被截断
           - 多行脚本请用 `--file <本地脚本.ps1>` 或 `--stdin`；切 `cmd` 用 `--shell cmd`
        3. **若某台主机尚未开启 OpenSSH（严禁使用 SSH 密码登录，仅允许密钥/证书认证）**：
           - 先运行 `\(cliCommand) test "<主机名>" --json` 确认；
           - 如本机尚未生成密钥，可运行 `\(cliCommand) ssh-keygen --json`；
           - 经我同意后，运行 `\(cliCommand) ssh-setup "<主机名>" --apply` 自动在远端安装 OpenSSH（支持自定义端口、自动写入公钥并禁用密码登录）。
        4. **仅当目标软件无命令行、必须操作图形界面时，使用无头截屏与键鼠注入**：
           - 截屏：`\(cliCommand) screenshot "<主机名>" --out /tmp/win.png --max-width 1280 --json`
           - 注入动作并回传截图：`\(cliCommand) input "<主机名>" click <x> <y> --headless --screenshot-after --out /tmp/after.png --json`
           - 组合键：`\(cliCommand) input "<主机名>" key "win+r" --headless`；文本：`\(cliCommand) input "<主机名>" type "内容" --headless`

        ## 必须遵守的安全边界
        - **绝不索要、输出或传递明文密码**；工具会自动读取 WinInMac macOS 钥匙串或环境变量。
        - **遇到退出码 `4`（安全护栏拦截的高危命令，如关机、重启、禁用网卡/防火墙、停止 sshd/TermService、格式化磁盘、递归删系统目录）必须立刻停止并向我确认**，严禁未经我明确授权擅自追加 `--yes`。
        - **不要擅自使用 `--allow-hijack` 或 `--trust-changed-cert`**：若提示桌面会话在线或 TLS 证书指纹变更，请先向我报告并等待指令。
        - 变更配置前先执行只读命令确认当前状态，变更后执行校验命令并如实汇报实际输出。
        """
    }
}
