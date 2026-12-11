<div align="center">

<img src="Sources/WinInMac/Resources/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="112" height="112" alt="WinInMac 图标" />

# WinInMac

**面向 Apple Silicon Mac 的原生 Windows 远程桌面与融合模式（RemoteApp）客户端**

*参考 Parallels Desktop 的顺滑交互与 Mac 原生体验 —— 无需本地运行虚拟机，也无需在 Windows 安装额外代理。*

[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-blue.svg)](LICENSE)
[![Platform: Apple Silicon](https://img.shields.io/badge/Platform-Apple%20Silicon%20(arm64)-black.svg)](#系统要求)
[![macOS 14.0+](https://img.shields.io/badge/macOS-14.0%20Sonoma%2B-0A84FF.svg)](#系统要求)
[![Built with Swift + Metal + FreeRDP 3](https://img.shields.io/badge/Engine-SwiftUI%20%2B%20Metal%20%2B%20FreeRDP%203-2E8B57.svg)](#架构概览)

[English](README.md) | **简体中文**

</div>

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

### 声音透传、Mac 文件夹共享、双向剪贴板与拖放传输
- **Windows 声音播放到 Mac**：通过 FreeRDP `rdpsnd`（`sys:mac`）将远端 Windows 音频直接输出至 macOS 音频设备（默认开启，可按主机关闭）。
- **Mac 文件夹共享（`rdpdr`）**：可在连接设置中选择共享 **下载（Downloads）**、**桌面（Desktop）** 或任意自定义文件夹，直接在 Windows 资源管理器中访问 Mac 文件。
- **全格式双向剪贴板**：支持 UTF-16LE 纯文本（自动互转 `\n` ↔ `\r\n`）、`PNG` / `CF_DIB` 图片与截图（上限 32 MB）、文件与文件夹复制粘贴（`FileGroupDescriptorW` / `FILECONTENTS`，单次上限 512 MB），可按连接随时开关。
- **Finder 文件直接拖放**：将 Mac 访达中的文件或文件夹直接拖入 WinInMac 桌面或 RemoteApp 窗口并松开，即可自动完成发布、焦点点击与粘贴传输。

### 无缝模式切换与诚实的断线恢复
- **紧凑桌面工具栏与控制中心**：完整桌面窗口右上角提供紧凑型 Mac 工具栏（一键切到独立应用窗口、快捷键/剪贴板开关、组合键发送菜单、适应分辨率）；控制中心清晰区分当前会话模式（桌面 / 独立窗口），一键切换或断线重连。
- **诚实的恢复机制**：关闭会话窗口默认仅断开连接，不注销 Windows；支持合盖唤醒、网络切换自动有界指数退避重连，并明确区分**「已恢复原会话」**与**「远端已注销或重启，无法恢复原会话」**。

### 安全与隐私优先
- 强制要求 **NLA + TLS** 握手（禁用不安全的旧版 RDP 加密）。
- 严格遵循 **TOFU SHA-256** 证书核验，首次信任与指纹变更均弹出明显对比警告，绝不静默放行。
- 默认不保存密码；启用后安全存入 macOS 钥匙串（`KeychainStore`），删除连接时支持同步清除。
- 日志绝不记录密码、凭据或剪贴板明文。

### 面向 AI 与自动化的 CLI / Local IPC 模式
- **菜单栏一键安装与提示词导出**：在 **AI → AI 接入设置…** 菜单中可一键安装/卸载 `wininmac` 命令行入口、自动写入 `~/.zshrc` PATH、开关本机 IPC，或通过 **AI → 复制 AI 提示词** 直接复制带主机清单与安全护栏的 AI Agent 提示词。
- **SSH 优先 + 无头 RDP 兜底**：通过 `wininmac exec <主机> "<PowerShell>"` 直接管理远端服务器——SSH 强制仅使用密钥/证书认证（禁止密码登录），每台主机可单独配置 SSH 端口（默认 `22`）、私钥与证书；支持 `wininmac ssh-keygen`、`wininmac test` 与 `wininmac ssh-setup --apply` 一键开启并加固远端 OpenSSH，端口不可用时按需回退无头 RemoteApp（RAIL + `rdpdr`）。
- **无头截屏与 GUI 键鼠控制**：支持 `wininmac screenshot` 直接导出帧缓冲 PNG（无需开窗口、无需 macOS 录屏权限），以及 `wininmac input`（点击、拖拽、组合键、Unicode 文本、批量操作与 `--screenshot-after`）。详见 [AI 与 CLI 使用指南](docs/AI-CLI-Guide.md)。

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
- **远端主机**：已开启远程桌面（RDP / NLA）的 Windows 10/11 专业版（局域网或已有 VPN 直连）

---

## 下载安装

前往 [GitHub Releases](https://github.com/PaddyDu/WinInMac/releases/latest) 下载最新的 `WinInMac-arm64.dmg`（适用 Apple Silicon `arm64`，macOS 14.0+），打开镜像后将 **WinInMac.app** 拖入 **应用程序（Applications）** 即可使用。

> 开源构建目前采用本地 Ad-hoc 签名（暂未购买 Apple 开发者公证证书）。如果首次打开提示「已损坏」或「无法验证开发者」，在终端执行以下命令解除隔离属性即可：
> ```bash
> xattr -cr /Applications/WinInMac.app
> ```

---

## 从源码构建（开发者）

1. 安装 Xcode 16+ 与构建工具（`cmake`、`ninja`、`xcodegen`；仅当不执行 `scripts/build-deps.sh` 直接跑测试时才需要 Homebrew 版 `freerdp`）：

```bash
brew install cmake ninja xcodegen
```

2. 编译兼容 macOS 14.0+ 的独立 OpenSSL 与 FreeRDP 3 依赖、生成 Xcode 工程并运行全部 132 项单元测试（将编译警告视为错误）：

```bash
bash scripts/build-deps.sh
xcodegen generate
xcodebuild -project WinInMac.xcodeproj -scheme WinInMac -destination 'platform=macOS,arch=arm64' SWIFT_TREAT_WARNINGS_AS_ERRORS=YES test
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
    UI["SwiftUI 控制中心与设置表单"] --> WM["SessionWindowManager 会话管理"]
    WM --> Desktop["RemoteSessionWindowController + MetalDesktopView"]
    WM --> Rail["RailSessionCoordinator + MetalRailSurfaceView"]
    Rail --> Dock["DockProxyManager 与 WinInMacAppProxy"]
    Desktop --> SC["RDPSessionController 与 InputDispatcher"]
    Rail --> SC
    SC --> Core["Core 核心模块（快捷键、光标、剪贴板、重连、安全）"]
    SC --> Bridge["Sources/RDPBridge（C 桥接层 -> FreeRDP 3）"]
```

| 目录 | 职责说明 |
|---|---|
| [`Sources/RDPBridge/`](Sources/RDPBridge) | FreeRDP 3 C 桥接层：NLA/TLS 与 TOFU 证书回调、GDI BGRA32 帧缓冲、`disp` 动态分辨率、`cliprdr`（文本/图片/文件）、`rdpsnd` 音频、`rdpdr` 共享目录、`rdpPointer` 光标、`rail` RemoteApp 与图标/AppID、扩展鼠标与焦点按键同步 |
| [`Sources/WinInMac/Core/`](Sources/WinInMac/Core) | 数据模型、钥匙串存储、TOFU 证书信任库、XT Scancode 映射、Mac 快捷键状态机、`NSCursor` 解码器、桌面/RAIL 坐标转换、剪贴板编解码与路径校验、Dock 图标合成器、快速启动命令解析器、重连状态机 |
| [`Sources/WinInMac/Session/`](Sources/WinInMac/Session) | `RDPSessionController` 会话控制器、无阻塞 `InputDispatcher`、剪贴板轮询同步与 Finder 拖放处理 |
| [`Sources/WinInMac/Rendering/`](Sources/WinInMac/Rendering) | Metal BGRA32 视图（`MetalDesktopView`、`MetalRailSurfaceView`、共享 RAIL 帧缓冲）与着色器 |
| [`Sources/WinInMac/Window/`](Sources/WinInMac/Window) | `SessionWindowManager`、`RemoteSessionWindowController`（工具栏与窗口位置记忆）、`RailSessionCoordinator`、菜单栏状态控制与 `DockProxyManager` |
| [`Sources/WinInMac/UI/`](Sources/WinInMac/UI) | 控制中心、连接编辑页（含共享文件夹与音频开关）、`⌘⇧N` 快速启动器、密码/证书弹窗与会话浮层 |
| [`Sources/WinInMacAppProxy/`](Sources/WinInMacAppProxy) | 零 Homebrew 依赖的轻量 Dock 代理进程（嵌入 `Contents/Helpers/WinInMacAppProxy`） |
| [`Tests/WinInMacTests/`](Tests/WinInMacTests) | 覆盖快捷键、扫描码、光标解码、坐标映射、RAIL 窗口与 Dock 图标、剪贴板编解码与安全校验、重连状态机、钥匙串与证书信任的单元测试 |

---

## 致谢

- 感谢 [FreeRDP 3](https://www.freerdp.com/) 提供的底层 RDP、`MS-RDPEDISP`、`MS-RDPERP`（RemoteApp）、`cliprdr`、`rdpsnd` 与 `rdpdr` 协议支持。
- 感谢 [LINUX DO](https://linux.do) 社区 —— 新的理想型社区，提供优质的开源交流氛围与展示平台；本项目认可并支持 LINUX DO 社区的开源分享精神。
- 欢迎前往 [LINUX DO 社区原帖](https://linux.do/t/topic/3307451) 交流使用心得与反馈建议。

## 开源许可

本项目采用 [Apache License 2.0](LICENSE) 开源协议，与 FreeRDP 3 保持一致。
