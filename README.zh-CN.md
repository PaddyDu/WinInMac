<div align="center">

<img src="Sources/WinInMac/Resources/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="112" height="112" alt="WinInMac 图标" />

# WinInMac

**面向 Apple Silicon Mac 的原生 Windows 远程桌面、融合模式（RemoteApp）与 AI Agent CLI 客户端**

*把远端 Windows 主机或云服务器变成 Mac 原生独立窗口 —— 120Hz Metal 流畅渲染、Parallels 级键鼠人体工学，并内置 AI 命令行与无头自动化能力，零本地虚拟机开销。*

[![Release](https://img.shields.io/github/v/release/PaddyDu/WinInMac?label=Release&color=0A84FF)](https://github.com/PaddyDu/WinInMac/releases/latest)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-blue.svg)](LICENSE)
[![Platform: Apple Silicon](https://img.shields.io/badge/Platform-Apple%20Silicon%20(arm64)-black.svg)](#系统要求)
[![macOS 14.0+](https://img.shields.io/badge/macOS-14.0%20Sonoma%2B-0A84FF.svg)](#系统要求)
[![Built with Swift + Metal + FreeRDP 3](https://img.shields.io/badge/Engine-SwiftUI%20%2B%20Metal%20%2B%20FreeRDP%203-2E8B57.svg)](#架构概览)
[![LINUX DO](https://img.shields.io/badge/Community-LINUX%20DO-1D2535.svg)](https://linux.do/t/topic/3307451)

[English](README.md) | **简体中文**

[下载与快速上手](#下载与快速上手) · [为什么选 WinInMac](#为什么选择-wininmac) · [AI Agent 命令行](#面向-ai-agent-的-wininmac-cli--local-ipc) · [核心特性](#核心特性) · [适用边界](#适用边界) · [快捷键](#快捷键与手势速查) · [源码构建](#从源码构建开发者)

</div>

---

## 为什么选择 WinInMac？

在 Mac 上用 Windows，常见方案往往各缺一块：本地虚拟机（Parallels / VMware）极占内存、硬盘和电量；传统免费 RDP 客户端把所有窗口关在一个大框里、`⌘C`/`⌘V` 别扭、窗口缩放发糊，AI 编程助手也很难在不打断桌面的前提下安全操作远端 Windows。**WinInMac** 专门补齐这些体验：

| 能力对比 | WinInMac | 传统 RDP 客户端 | 本地虚拟机（Parallels / VMware） |
|---|---|---|---|
| **本地资源占用** | 仅客户端（约百 MB 内存，无虚拟机磁盘） | 轻量 | 16–64 GB 磁盘 + 4–16 GB 内存 |
| **融合模式独立窗口（`MS-RDPERP`）** | 每个 Windows 应用独立为 Mac 无边框 `NSWindow` | 多为单窗口整屏桌面 | 支持（仅限本机虚拟机） |
| **macOS 程序坞驻留与图标** | 自动提取 512×512 圆角图标进 `~/Applications/WinInMac Apps/` | 不支持 | 支持 |
| **120Hz Metal + Retina 动态分辨率** | 原生 `CAMetalLayer` + `MS-RDPEDISP` 自适应 + 高清 `NSCursor` | 常限帧或缩放模糊 | 支持 |
| **Mac 键鼠人体工学** | `⌘`/`⌥` 快捷键映射、`⌘⇧N` 启动器、双指捏合缩放、Finder 拖放 | 基础键位透传 | 支持 |
| **AI Agent 自动化（`wininmac` CLI）** | 内置 CLI + 仅密钥 SSH + 无头帧缓冲截图与 GUI 控制 | 不支持 | 需自行拼脚本 |
| **开源协议与部署复杂度** | **Apache-2.0 开源**，单 `.app` 零 Homebrew 运行时依赖 | 闭源或体验割裂 | 商业付费订阅 |

---

## 下载与快速上手

1. 前往 [GitHub Releases](https://github.com/PaddyDu/WinInMac/releases/latest) 下载最新的 **`WinInMac-arm64.dmg`**（适用 Apple Silicon `arm64`，macOS 14.0 Sonoma 及以上）。
2. 打开镜像后将 **WinInMac.app** 拖入 **应用程序（Applications）** 即可使用。
3. 开源构建采用本地 Ad-hoc 签名（暂未购买 Apple 开发者公证证书），首次打开如提示「已损坏」或「无法验证开发者」，在终端执行以下命令即可：
   ```bash
   xattr -cr /Applications/WinInMac.app
   ```
4. 已安装 `v0.1.4+` 的用户，可在控制中心标题旁出现 `new` 提示时直接更新，或点击顶部菜单 **WinInMac → 检查更新…** 应用内升级。

---

## 面向 AI Agent 的 `wininmac` CLI + Local IPC

让 **Claude Code**、**Codex**、**Cursor** 或自动化脚本直接管理远端 Windows 服务器与工作站 —— **后台静默执行，不顶掉你正在操作的桌面会话**。

### 菜单栏三步引导配置

在顶部菜单点击 **AI → AI 接入设置…**（或控制中心右上角 **AI 接入** 按钮），按面板 3 步即可配好：

1. **第 1 步 · 安装本机命令行工具**：一键安装 `~/.local/bin/wininmac`（直接复用已保存的主机配置与 macOS 钥匙串授权），支持自动写入 `~/.zshrc` PATH。
2. **第 2 步 · 在 Windows 上开启免密 SSH（推荐）**：自动生成专用 Ed25519 密钥（`~/.ssh/wininmac_ed25519`），选择主机与自定义 SSH 端口（默认 `22`，实时同步），一键复制跨语言安全的 Windows OpenSSH 加固脚本（使用 Well-Known SID `*S-1-5-32-544:F` / `*S-1-5-18:F` 与 `sshd.exe -t` 校验并禁用密码登录），并可直接在面板内点击 **测试 SSH 连接** 验证连通性与免密认证。
3. **第 3 步 · 复制提示词发给你的 AI**：一键复制包含主机清单、CLI 规范与安全护栏的接入提示词，直接发给 AI Agent 即可开工。

### AI 可以直接做什么

```bash
# 查看已配置主机与当前活跃的 GUI 会话
wininmac ls --json
wininmac status --json

# SSH 优先执行 PowerShell / pwsh / cmd（UTF-16LE -EncodedCommand + UTF-8，不影响当前 RDP 桌面）
wininmac exec "办公室台式机" "Get-Service | Where-Object Status -eq Running | Select-Object -First 10 Name,Status | ConvertTo-Json" --json
wininmac exec "办公室台式机" --file ./deploy.ps1 --cwd "C:\Apps\MyService" --timeout 60

# 当远端只开 3389 或需要操作纯图形软件时：无头 RDP RAIL、帧缓冲截图与键鼠控制
wininmac screenshot "办公室台式机" --out /tmp/win.png --max-width 1280 --json
wininmac input "办公室台式机" click 420 310 --headless --screenshot-after --out /tmp/after.png
wininmac input "办公室台式机" type "你好 WinInMac" --headless
```

### 默认安全护栏

- **SSH 强制仅密钥 / 证书认证**：固定传递 `PasswordAuthentication=no`、`KbdInteractiveAuthentication=no`、`PreferredAuthentications=publickey`，支持每台主机独立配置 **SSH 端口**、私钥与 OpenSSH 证书（`*-cert.pub`），并自动关闭非交互场景的 `ControlMaster` 多路复用，避免本机 `~/.ssh/config` 缺失 socket 目录时报错。
- **禁止命令行明文密码**：不支持 `--password` 参数（无头回退默认读取 macOS 钥匙串，或通过 `WININMAC_PASSWORD` / `--password-env` / `--password-stdin` 安全传入）。
- **防顶撞活跃桌面**：无头回退检测到 GUI 正在使用同一主机时默认拒绝顶撞（需显式 `--allow-hijack`）；本机 IPC（`~/Library/Caches/WinInMac/ipc.sock`）采用 `0700`/`0600` 防符号链接校验与双向 UID 认证，并可在顶部 **AI** 菜单随时一键开关。
- **高危命令拦截与脱敏审计**：关机/重启、禁用网卡或防火墙、停止 `sshd`/`TermService`、格式化磁盘及递归删除系统目录默认拦截（退出码 `4`，必须显式 `--yes`），所有 CLI 操作自动掩码敏感字段并记录至 `0600` 权限的 `~/Library/Application Support/WinInMac/cli-audit.jsonl`。

完整命令与安全细则见 [AI 与 CLI 使用指南](docs/AI-CLI-Guide.md)。

---

## 核心特性

### 融合模式独立窗口与程序坞驻留（`MS-RDPERP` / RemoteApp）
- **原生无边框独立窗口**：将单个 Windows 应用（如记事本、资源管理器、命令提示符、PowerShell、`||别名` 或自定义可执行文件路径）直接映射为 macOS 原生 `NSWindow`，共用 Metal 帧缓冲并仅重绘与脏区相交的窗口。
- **macOS 程序坞（Dock）原生驻留**：通过零 Homebrew 依赖的轻量助手 `WinInMacAppProxy`，自动在 `~/Applications/WinInMac Apps/` 下生成独立 `.app` 代理；自动提取 Windows 原生图标（`WindowIcon`、`WindowCachedIcon`、`ClientGetAppIdRequest`）并合成为 512×512 macOS 圆角网格图标，支持点击聚焦、`⌘Tab` 切换、Dock 右键窗口列表、**「在程序坞中保留」** 以及退出后从 Dock 图标冷启动一键直达。
- **顶部菜单栏状态控制（`NSStatusItem`）**：无干扰式菜单栏入口，可随时查看并切换当前运行的 Windows 窗口、快速启动常用应用、开关剪贴板/快捷键映射，或一键切换回完整桌面。
- **聚焦式快速启动器（`⌘⇧N`）**：内置 MRU 最近使用记录与 `⌘1`–`⌘6` 快捷数字启动，配合自动聚焦的单行 `Win+R` 运行框（输入 `cmd`、`calc`、`notepad`、`powershell`、`explorer` 等回车即启）。

### 120Hz Metal 流畅渲染与 Windows 原生光标同步
- **Retina 与动态分辨率适配（`MS-RDPEDISP`）**：基于 Metal BGRA32 渲染（`preferredFramesPerSecond = 120`，非事务化 `CAMetalLayer`），窗口缩放停止后自动同步远端实际分辨率，并记住每台主机的非全屏窗口位置与尺寸；远端不支持动态调整时保持比例缩放并在副标题诚实标出。
- **Windows 原生光标实时同步**：挂载 FreeRDP `rdpPointer`（支持 `LARGE_POINTER_FLAG_96x96 | 384x384` 高清指针），将 BGRA32 光标解码为预乘 Alpha 的 Retina `NSCursor`（工字输入光标、缩放箭头、手形、隐藏光标等），悬停即变且无隐藏指针残留。
- **离主线程并发输入调度**：键盘、滚轮、扩展按键与高频鼠标移动由独立 `.userInteractive` 队列（`InputDispatcher`）异步发送并自动合并移动帧，确保网络抖动时 Mac 界面依旧跟手。

### Parallels 级 Mac 键鼠人体工学
- **贴合 Mac 肌肉记忆的快捷键映射**：支持将常用 `⌘` 与 `⌥` 组合键自动映射为 Windows 习惯按键（可按连接单独开关），同时保留系统快捷键透传给 macOS。
- **触控板与多键鼠标增强**：高精度双指平滑滚动、**触控板双指捏合缩放**（`magnify` → `Ctrl+滚轮`）、鼠标**前进 / 后退侧键**透传、窗口切入自动同步 **Caps Lock** 状态，以及失焦/休眠/断线时自动释放全部修饰键防止卡键。

### 声音透传、Mac 文件夹共享、抗停滞双向剪贴板与拖放传输
- **Windows 声音播放到 Mac**：通过 FreeRDP `rdpsnd`（`sys:mac`）将远端 Windows 音频直接输出至 macOS 音频设备（默认开启，可按主机关闭）。
- **Mac 文件夹共享（`rdpdr`）**：可在连接设置中选择共享 **下载（Downloads）**、**桌面（Desktop）** 或任意自定义文件夹，直接在 Windows 资源管理器中访问 Mac 文件。
- **全格式双向剪贴板与停滞自愈**：支持 UTF-16LE 纯文本（自动互转 `\n` ↔ `\r\n`）、`PNG` / `CF_DIB` 图片与截图（上限 32 MB）、文件与文件夹复制粘贴（`FileGroupDescriptorW` / `FILECONTENTS`，单次上限 512 MB），可按连接随时开关。内置 `ClipboardChannelMonitor` 监控 `cliprdr` 握手与传输停滞，首次超时自动软重初始化，仍异常时弹出非阻断恢复提示条；多窗口并行时按当前聚焦窗口协调 macOS 剪贴板归属，避免后台会话互相抢占。
- **Finder 文件直接拖放**：将 Mac 访达中的文件或文件夹直接拖入 WinInMac 桌面或 RemoteApp 窗口并松开，即可自动完成发布、焦点点击与粘贴传输。

### 沉浸全屏、无缝模式切换与诚实的断线恢复
- **沉浸全屏与紧凑桌面工具栏**：全屏模式下自动隐藏顶部菜单栏、Dock 与工具栏（`autoHideMenuBar` / `autoHideDock` / `autoHideToolbar`），移至屏幕顶部按需唤出；窗口模式右上角提供紧凑型工具栏（一键切到独立应用窗口、快捷键/剪贴板开关、组合键发送菜单、适应分辨率）。
- **诚实的恢复机制与旧会话隔离**：关闭会话窗口默认仅断开连接，不注销 Windows；支持合盖唤醒、网络切换自动有界指数退避重连，并明确区分**「已恢复原会话」**与**「远端已注销或重启，无法恢复原会话」**；若检测到当前会话已被另一连接接管（`DISCONNECTED_BY_OTHER_CONNECTION`），立即停止自动重连并清除旧 cookie，防止新旧窗口反复抢占会话。

### 安全与隐私优先
- 强制要求 **NLA + TLS** 握手（禁用不安全的旧版 RDP 加密）。
- 严格遵循 **TOFU SHA-256** 证书核验，首次信任与指纹变更均弹出明显对比警告，绝不静默放行。
- 默认不保存密码；启用后安全存入 macOS 钥匙串（`KeychainStore`），删除连接时支持同步清除。
- 零遥测、无强制账号登录，日志绝不记录密码、凭据或剪贴板明文。

---

## 适用边界

WinInMac 聚焦于 **Apple Silicon Mac 通过局域网或 VPN 直连个人/办公 Windows 10/11 Pro 与 Windows Server** 时的流畅度、融合窗口、Mac 键鼠人体工学与 AI CLI 自动化。

如果你的工作流依赖 **RD Gateway、Azure Virtual Desktop / Windows 365 / Dev Box 订阅源、多显示器拼接，或 USB / 打印机 / 麦克风重定向**，微软官方 Windows App 目前覆盖更完整，建议按实际需求搭配使用。

---

## 快捷键与手势速查

开启「Mac 快捷键映射」后：

| 类别 | Mac 按键 / 手势 | Windows 行为 | 说明 |
|---|---|---|---|
| **macOS 系统保留** | `⌘Tab`、`⌘Q`、`⌘H`、`⌘M`、`⌘Space`、`⌘W`、`⌘,`、`⌘\``、`⌃⌘F`、`⌘⇧N` | 保留给 macOS | `⌘W` 关闭当前聚焦窗口 |
| **Windows 系统键** | `⌘D`、`⌘R` | `Win+D`、`Win+R` | 显示桌面、打开「运行」 |
| **常用编辑与效率** | `⌘C` / `V` / `X` / `A` / `Z` / `S` / `F` / `P` / `T` / `N` / `L` / `K` / `O` / `B` / `I` / `U` | `Ctrl+<键>` | 复制粘贴、新建标签、地址栏等 |
| **组合动作** | `⌘⇧Z` | `Ctrl+Y` | 重做（Redo） |
| | `⌘⇧T` / `⌘⇧F` / `⌘⇧P` / `⌘⇧K` | `Ctrl+Shift+T/F/P/K` | 恢复标签 / 全局查找 / 命令面板 |
| **缩放与视图** | `⌘+`、`⌘-`、`⌘0`、`⌘/` | `Ctrl+=`、`Ctrl+-`、`Ctrl+0`、`Ctrl+/` | 放大缩小与注释 |
| **前进与后退** | `⌘[`、`⌘]` | `Alt+←`、`Alt+→` | 资源管理器 / 浏览器前进后退 |
| **行首行尾与选区** | `⌘←`、`⌘→`（可加 `⇧`） | `Home`、`End`（可加 `Shift`） | 光标跳至或选中至行首 / 行尾 |
| | `⌘↑`、`⌘↓`（可加 `⇧`） | `Ctrl+Home`、`Ctrl+End`（可加 `Shift`） | 跳至或选中至文档开头 / 结尾 |
| | `⌘⌫` | `Shift+Home` + `Backspace` | 删除到当前行首 |
| **按词编辑** | `⌥←`、`⌥→`（可加 `⇧`） | `Ctrl+←`、`Ctrl+→`（可加 `Shift`） | 按词移动或按词选中 |
| | `⌥⌫`、`⌥⌦` | `Ctrl+Backspace`、`Ctrl+Delete` | 向左 / 向右删除整词 |
| **触控板与鼠标** | 双指捏合、鼠标侧键 4/5 | `Ctrl+滚轮`、浏览器前进/后退 | 平滑缩放与侧键导航 |

---

## Windows 10/11 专业版开启 RemoteApp 提示

Windows Server RDS 默认支持 RemoteApp。如果你直连普通 **Windows 10/11 专业版** 时首次启动独立应用遇到 `RAIL_EXEC_E_NOT_IN_ALLOWLIST` 提示，请在 Windows 主机的 **管理员 PowerShell** 中执行以下命令放行（WinInMac 弹窗内也会提供一键复制）：

```powershell
Start-Process reg -Verb RunAs -ArgumentList 'add "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Terminal Server\TSAppAllowList" /v fDisabledAllowList /t REG_DWORD /d 1 /f'
```

---

## 系统要求

- **硬件**：Apple Silicon Mac（M 系列芯片，`arm64`）
- **系统**：macOS 14.0 Sonoma 及以上
- **远端主机**：已开启远程桌面（RDP / NLA）的 Windows 10/11 专业版或 Windows Server（局域网或已有 VPN 直连；后台 AI CLI 模式推荐额外开启 Windows 原生 OpenSSH）

---

## 从源码构建（开发者）

1. 安装 Xcode 16+ 与构建工具（`cmake`、`ninja`、`xcodegen`；仅当不执行 `scripts/build-deps.sh` 直接跑测试时才需要 Homebrew 版 `freerdp`）：

```bash
brew install cmake ninja xcodegen
```

2. 编译兼容 macOS 14.0+ 的独立 OpenSSL 与 FreeRDP 3 依赖、生成 Xcode 工程并运行全部 143 项单元测试：

```bash
bash scripts/build-deps.sh
xcodegen generate
xcodebuild -project WinInMac.xcodeproj -scheme WinInMac -destination 'platform=macOS,arch=arm64' test
```

3. 打包独立 `.app` 与 `.dmg`（自动构建/复用 `build/deps/prefix` 中的 `14.0+` 精简动态库、嵌入 `WinInMacAppProxy`、执行 Ad-hoc 签名与系统兼容性校验）：

```bash
bash scripts/bundle-app.sh
```

打包产物位于 `build/WinInMac.app` 与 `build/WinInMac-arm64.dmg`。

---

## 架构概览

```mermaid
flowchart LR
    UI["SwiftUI 控制中心、三步 AI 引导与表单"] --> WM["SessionWindowManager 会话管理"]
    CLI["wininmac CLI (WinInMacCLI)"] --> SSH["SSHPowerShellRunner（仅密钥 SSH）"]
    CLI --> IPC["LocalIPCServer（0600 UID Unix Socket）"]
    CLI --> Headless["HeadlessRDPSession 无头会话"]
    IPC --> WM
    WM --> Desktop["RemoteSessionWindowController + MetalDesktopView"]
    WM --> Rail["RailSessionCoordinator + MetalRailSurfaceView"]
    Rail --> Dock["DockProxyManager 与 WinInMacAppProxy"]
    Desktop --> SC["RDPSessionController 与 InputDispatcher"]
    Rail --> SC
    Headless --> SC
    SC --> Core["Core 核心模块（快捷键、光标、剪贴板、重连、安全）"]
    SC --> Bridge["Sources/RDPBridge（C 桥接层 -> FreeRDP 3）"]
```

| 目录 | 职责说明 |
|---|---|
| [`Sources/RDPBridge/`](Sources/RDPBridge) | FreeRDP 3 C 桥接层：NLA/TLS 与 TOFU 证书回调、GDI BGRA32 帧缓冲与无头截图导出、`disp`、`cliprdr`（文本/图片/文件）、`rdpsnd` 音频、`rdpdr` 共享目录、`rdpPointer` 光标、`rail` RemoteApp 与图标/AppID、扩展鼠标与焦点按键同步 |
| [`Sources/WinInMac/Core/`](Sources/WinInMac/Core) | 数据模型、钥匙串与 TOFU 证书信任库、XT Scancode 映射、Mac 快捷键状态机、`NSCursor` 解码器、坐标转换、剪贴板编解码与安全校验、Dock 图标合成、快速启动解析、重连状态机、应用内更新及 CLI/SSH/IPC 核心工具（[`CLI/`](Sources/WinInMac/Core/CLI)） |
| [`Sources/WinInMac/CLI/`](Sources/WinInMac/CLI) | 单二进制 `@main` CLI 入口与子命令（`exec`、`ls`、`status`、`screenshot`、`input`、`rail`、`ssh-keygen`、`ssh-setup`、`test`、`prompt`、`install-cli`、`uninstall-cli`） |
| [`Sources/WinInMac/Session/`](Sources/WinInMac/Session) | `RDPSessionController`、无阻塞 `InputDispatcher`、`HeadlessRDPSession`、双向 UID 鉴权 `LocalIPCServer`、剪贴板同步与 Finder 拖放 |
| [`Sources/WinInMac/Rendering/`](Sources/WinInMac/Rendering) | Metal BGRA32 视图（`MetalDesktopView`、`MetalRailSurfaceView`、共享 RAIL 帧缓冲）与着色器 |
| [`Sources/WinInMac/Window/`](Sources/WinInMac/Window) | `SessionWindowManager`、`RemoteSessionWindowController`（工具栏与窗口位置记忆）、`RailSessionCoordinator`、菜单栏状态控制与 `DockProxyManager` |
| [`Sources/WinInMac/UI/`](Sources/WinInMac/UI) | 控制中心、连接编辑页（含共享文件夹、音频与主机独立 SSH 端口/密钥设置）、三步引导式 `AIToolsSheet`、`⌘⇧N` 快速启动器、密码/证书/更新弹窗 |
| [`Sources/WinInMacAppProxy/`](Sources/WinInMacAppProxy) | 零 Homebrew 依赖的轻量 Dock 代理进程（嵌入 `Contents/Helpers/WinInMacAppProxy`） |
| [`Tests/WinInMacTests/`](Tests/WinInMacTests) | 覆盖快捷键、扫描码、光标、坐标映射、RAIL 与 Dock 图标、剪贴板编解码与停滞监控、全屏激活策略、重连状态机、钥匙串与证书信任、PowerShell 编码与 CLI/IPC/SSH 安全的 143 项单元测试 |
| [`docs/AI-CLI-Guide.md`](docs/AI-CLI-Guide.md) | 面向 AI Agent 与自动化运维的 CLI 使用与安全细则文档 |

---

## 致谢

- 感谢 [FreeRDP 3](https://www.freerdp.com/) 提供的底层 RDP、`MS-RDPEDISP`、`MS-RDPERP`（RemoteApp）、`cliprdr`、`rdpsnd` 与 `rdpdr` 协议支持。
- 感谢 [LINUX DO](https://linux.do) 社区 —— 新的理想型社区，提供优质的开源交流氛围与展示平台；本项目认可并支持 LINUX DO 社区的开源分享精神。
- 欢迎前往 [LINUX DO 社区原帖](https://linux.do/t/topic/3307451) 交流使用心得与反馈建议。

## 开源许可

本项目采用 [Apache License 2.0](LICENSE) 开源协议，与 FreeRDP 3 保持一致。
