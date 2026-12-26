# HyperSwitch

[English](README.md) | **简体中文**

面向键盘的 macOS 应用 / 窗口切换器。按住快捷键浏览正在运行的应用或窗口（可带实时缩略图），松手即可切换。为当前 macOS 原生重写。

HyperSwitch 在后台运行，默认同时显示菜单栏图标和 Dock 图标。两者都可以在 **设置 → 外观** 中隐藏；如果都隐藏了，再次打开 HyperSwitch 即可恢复菜单栏图标。

| | |
|---|---|
| **版本** | 1.0.2 |
| **平台** | macOS 26.0+，Apple Silicon（`arm64`） |
| **Bundle ID** | `com.hyperswitch.HyperSwitch` |
| **界面语言** | 英语、简体中文 |
| **许可证** | [MIT](LICENSE) |

---

## 界面截图

所有设置页均提供英语与简体中文两种界面。界面语言可在 **设置 → 关于 → 语言** 中切换。

| | English | 简体中文 |
|---|---|---|
| **通用** —— 窗口切换器快捷键、延迟、包含范围 | ![General](images/settings-general-en.png) | ![通用](images/settings-general-zh.png) |
| **应用切换器** —— ⌘ Tab 预览与延迟 | ![App Switcher](images/settings-app-switcher-en.png) | ![应用切换器](images/settings-app-switcher-zh.png) |
| **操作体验** | ![Interaction](images/settings-interaction-en.png) | ![操作体验](images/settings-interaction-zh.png) |
| **外观** | ![Appearance](images/settings-appearance-en.png) | ![外观](images/settings-appearance-zh.png) |

---

## 功能

### 应用与窗口切换
- 全局快捷键打开应用切换器或窗口切换器
- 实时缩略图（需屏幕录制）与可选全尺寸预览
- 搜索、方向键导航、Return 激活、Escape 取消
- 非当前桌面（Space）窗口的指示
- 可配置延迟、缩略图尺寸、外观与交互

### 设置
- **通用** — 登录启动、窗口切换器快捷键、延迟与校准、包含范围、快捷键冲突
- **应用切换器** — 接管 ⌘ Tab、延迟、自动激活
- **交互** — 切换器打开时的键盘与指针行为
- **外观** — 主题、颜色、布局、Dock 图标与菜单栏图标
- **关于** — 版本、语言、权限状态、恢复默认值

---

## 系统要求

- **macOS 26.0** 或更高
- **Apple Silicon** Mac
- 从源码构建需要 **Xcode** 命令行工具
- **[XcodeGen](https://github.com/yonaskolb/XcodeGen)**（本机可用 `brew install xcodegen`）

### 权限

| 权限 | 是否必须 | 用途 |
|---|---|---|
| **辅助功能（Accessibility）** | 必须 | 事件监听、激活窗口、驱动切换器 |
| **屏幕录制（Screen Recording）** | 可选 | 实时缩略图与窗口标题 |

请在 **系统设置 → 隐私与安全性** 中授权。没有辅助功能时 HyperSwitch 无法工作。

---

## 安装（源码构建）

```bash
# 可选但强烈建议：本地稳定签名，避免每次重建丢权限
./scripts/setup-signing.sh

# Debug 构建 → /Applications/HyperSwitch.app
./scripts/build.sh

# Release 构建
CONFIG=Release ./scripts/build.sh

# 务必通过 Launch Services 启动
open /Applications/HyperSwitch.app
```

> **重要：** 不要从 shell 直接运行二进制。那会继承*终端*的 TCC 授权，权限会看起来已开启、实际并未授予应用。

### 发布包（DMG）

```bash
./scripts/release.sh
```

生成 `dist/HyperSwitch.dmg`。若有 **Developer ID Application** 证书及公证凭据（`HyperSwitchNotary`），脚本会额外签名并公证；否则保留本地 / ad-hoc 签名。`/Applications` 中的副本不会被改动。

推送到 `main` 时 GitHub Actions 会先运行单元测试，再构建并把 DMG 发布到 [Releases](../../releases)。CI 产物通常为 **ad-hoc 签名**。从浏览器或 AirDrop 下载后若被 Gatekeeper 拦截，可先清除隔离标记：

```bash
xattr -d com.apple.quarantine /path/to/HyperSwitch.dmg
```

然后打开磁盘映像，将 HyperSwitch 拖入「应用程序」。

### 应用图标

```bash
swift scripts/make-icon.swift /tmp
# 将 PNG 放入 Sources/HyperSwitch/Resources/Assets.xcassets/AppIcon.appiconset/
```

---

## 使用

1. 安装并打开 HyperSwitch。
2. 授予**辅助功能**（以及可选的**屏幕录制**）。
3. 使用配置的快捷键打开切换器；导航后松手（或按 Return）完成切换。
4. 从菜单栏图标打开设置。

---

## 项目结构

```
hyperswitch/
├── project.yml                 # XcodeGen 工程定义
├── scripts/
│   ├── build.sh                # 生成工程、构建、安装、签名
│   ├── release.sh              # Release 构建 + DMG（可选公证）
│   ├── setup-signing.sh        # 本地自签名，稳定 TCC
│   ├── clean-install.sh        # 重置设置、权限与签名身份后重新构建
│   ├── verify-hotkeys.sh       # 检查运行中应用的事件监听与 ⌘ Tab 接管
│   ├── restore-system-hotkeys.swift  # 应用被强制结束后归还 ⌘ Tab
│   ├── install-xcodegen.sh     # CI 使用的固定版本 XcodeGen
│   ├── lib/                    # 脚本共用的产物检查与签名
│   ├── make-icon.swift         # 生成 iconset
│   ├── extract-strings.py      # 检查缺失 / 过期本地化键
│   └── write-translations.py   # 根据表重写 Localizable.xcstrings
├── Sources/HyperSwitch/
│   ├── App/                    # 入口、状态栏、前台策略
│   ├── Core/                   # 偏好、权限、本地化
│   ├── Settings/               # 设置面板
│   ├── Switcher/               # 切换器 UI、快捷键、模型
│   ├── System/                 # AX、CGS、键码
│   ├── Thumbnails/             # ScreenCaptureKit 缩略图
│   ├── UI/                     # 设计常量
│   ├── Windows/                # 窗口索引与操作
│   └── Resources/              # Info.plist、entitlements、资源、字符串
└── Tests/HyperSwitchTests/
```

`HyperSwitch.xcodeproj/`、`.build/`、`dist/` 为生成物，已 gitignore。

---

## 开发

```bash
xcodegen generate
./scripts/build.sh
open HyperSwitch.xcodeproj
```

### 说明

- **App Sandbox 必须关闭**，否则无法对其他应用使用 Accessibility。
- **签名：** `build.sh` 优先使用 `setup-signing.sh` 的 “HyperSwitch Local Signing”，否则 ad-hoc。
- **Swift 6**，默认 Actor 隔离 `MainActor`，严格并发。
- 界面语言可跟随系统，或强制英语 / 简体中文。

### 本地化辅助

```bash
scripts/extract-strings.py          # 缺失 / 过期键
scripts/write-translations.py       # 按表重写 Localizable.xcstrings
```

---

## 卸载

1. 从菜单栏图标退出 HyperSwitch，⌘ Tab 会同时归还给系统。如果应用是被强制结束的，请在第 3 步之前运行 `swift scripts/restore-system-hotkeys.swift`。
2. `rm -rf /Applications/HyperSwitch.app`
3. 可选：`defaults delete com.hyperswitch.HyperSwitch 2>/dev/null || true`

---

## 相关项目

- **[HyperDock](https://github.com/trunkszi/hyperdock)** —— 将指针悬停在 Dock 图标上，即可预览该应用的所有窗口（包括已最小化、以及位于其他桌面的窗口），点击直达目标窗口。

两者构建方式一致——同为菜单栏代理应用，使用相同的「辅助功能 / 屏幕录制」权限，同样提供英语与简体中文界面——且定位互补：HyperSwitch 用键盘抵达窗口，HyperDock 用指针从 Dock 抵达窗口。两者可同时运行，互不冲突。

---

## 许可证

本项目采用 [MIT License](LICENSE) 开源许可。
