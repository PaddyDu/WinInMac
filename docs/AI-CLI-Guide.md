# WinInMac AI & CLI 管理指南

WinInMac 内置了面向 AI Agent 与自动化脚本的 **CLI + Local IPC** 模式，可直接通过 `WinInMac.app/Contents/MacOS/WinInMac` 运行，无需额外桌面窗口即可管理远端 Windows 服务器。

## 为什么采用「SSH 优先 + 无头 RDP 兜底」？

- **不顶掉你的桌面**：Windows 10/11 Pro 只允许 1 个并发交互式 RDP 会话。开启 Windows 原生 OpenSSH 后，AI 在后台跑 PowerShell 命令、查服务、看日志完全走 SSH，不影响你正在 WinInMac 中操作的桌面。
- **零转义与强制 UTF-8**：所有 PowerShell 脚本均通过 UTF-16LE Base64 (`-EncodedCommand`) 传参，并强制注入 UTF-8 输出编码，避免引号转义丢失与中文 GBK 乱码。
- **GUI 兜底（无头 RDP）**：如果目标机只开放了 3389 端口，或需要操作纯图形界面软件，可直接用 `exec --transport rail`、`screenshot`、`input` 复用已连接的 GUI 会话或无头直连。

---

## 1. 在 WinInMac 菜单中一键安装与配置（推荐）

1. 打开 **WinInMac**，在顶部菜单栏点击 **WinInMac → 安装命令行工具…**（已安装时显示 **命令行工具设置…**）或 **AI → AI 接入设置…**（也可点击控制中心右上角的 **AI 接入** 图标）。
2. 在弹窗中点击 **安装命令行**（安装到 `~/.local/bin/wininmac`）；若尚未加入 `PATH`，可直接点击 **写入 ~/.zshrc PATH**。
3. 点击 **复制 AI 提示词**，即可把包含主机清单、命令规范与安全护栏的完整提示词直接发给 Claude Code / Codex / Cursor 等 AI Agent。

也可通过终端直接安装或卸载：

```bash
/Applications/WinInMac.app/Contents/MacOS/WinInMac install-cli --add-to-path
wininmac uninstall-cli
wininmac prompt
```

---

## 2. 生成 SSH 密钥并一键开启远端 OpenSSH（仅密钥/证书认证）

WinInMac 的 SSH 连接强制使用 **公钥 / OpenSSH 证书认证**（客户端传参 `PasswordAuthentication=no` / `PreferredAuthentications=publickey`，拒绝 SSH 密码登录），每台主机可在连接编辑页独立配置 **SSH 端口（默认 `22`）**、私钥与可选证书（`*-cert.pub`）。

```bash
# 一键生成本机 Ed25519 密钥对（默认位于 ~/.ssh/wininmac_ed25519）
wininmac ssh-keygen

# 检测某台主机的 SSH / RDP 连通性、密钥认证状态与钥匙串密码状态
wininmac test "你的连接名" --json

# 仅查看生成脚本（默认使用主机配置的 SSH 端口，或用 --ssh-port 指定自定义端口）
wininmac ssh-setup "你的连接名" --ssh-port 2222

# 通过无头 RDP RAIL 自动在远端安装 OpenSSH、写入公钥、修改端口并禁用密码登录
wininmac ssh-setup "你的连接名" --apply
```

---

## 3. 常用 AI 运维命令

### 查看已保存主机与在线会话

```bash
wininmac ls --json
wininmac status --json
```

### 执行 PowerShell / pwsh / cmd

```bash
# SSH 优先，失败自动回退到无头 RDP RAIL
wininmac exec "办公室台式机" "Get-Service | Where-Object Status -eq Running | Select-Object -First 10 Name,Status | ConvertTo-Json" --json

# 指定 pwsh 或 cmd
wininmac exec "办公室台式机" --shell cmd "ipconfig /all"
wininmac exec "办公室台式机" --file ./deploy.ps1 --cwd "C:\Apps\MyService" --timeout 60

# 强制走无头 RAIL（不走 SSH）
wininmac exec "办公室台式机" --transport rail "hostname"
```

### 远端截屏与键鼠控制（无头或复用活跃会话）

```bash
# 直接读取 RDP 帧缓冲导出 PNG（无需开窗口，无需 macOS 录屏权限）
wininmac screenshot "办公室台式机" --out /tmp/win.png --max-width 1280 --json

# 点击（支持 --right / --double）、输入中英文文本（Unicode）并立即截图回传
wininmac input "办公室台式机" click 420 310 --headless --screenshot-after --out /tmp/after.png
wininmac input "办公室台式机" key "win+r" --headless
wininmac input "办公室台式机" type "notepad.exe" --headless
wininmac input "办公室台式机" batch '[{"kind":"click","x":300,"y":200},{"kind":"type","text":"你好 WinInMac"},{"kind":"key","keyCombo":"enter"}]' --screenshot-after
```

### 控制正在运行的 RemoteApp 会话

```bash
wininmac rail windows "办公室台式机" --json
wininmac rail launch "办公室台式机" "notepad.exe"
```

---

## 4. 安全护栏与审计日志

- **拒绝命令行明文密码**：不支持 `--password` 命令行参数（防 `ps`/shell history 泄露），无头回退默认读取 macOS 钥匙串，也支持 `WININMAC_PASSWORD`、`--password-env <VAR>` 或 `--password-stdin`。
- **本地 IPC 双向 UID 校验**：Unix Socket 位于 `~/Library/Caches/WinInMac/ipc.sock`（`0700` 目录 + `0600` Socket，拒绝符号链接并验证对端 UID）；可在顶部「AI」菜单取消勾选「允许 AI 控制当前会话」随时关闭。
- **会话防顶撞**：回退 RDP 时若检测到 GUI 已有活跃会话，默认拒绝顶撞（需 `--allow-hijack`）。
- **高危命令拦截**：`Stop-Computer`、`Restart-Computer`、`Disable-NetAdapter`、关闭防火墙、停止 `sshd`/`TermService`、格式化磁盘或递归删除系统目录默认拦截（退出码 `4`），必须显式追加 `--yes`。
- **脱敏审计日志**：命令记录自动脱敏（掩码 `Bearer`、`ConvertTo-SecureString`、`-Password`、`api_key` 等）并限权 `0600` 保存在 `~/Library/Application Support/WinInMac/cli-audit.jsonl`。
