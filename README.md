# Antigravity iOS Native (`agy-ios-native`)

专为自托管 **Antigravity Web Console (`agy-web`)** 打造的纯原生 SwiftUI iOS 客户端（`v6.7.1`），支持 iOS 16.2+。

---

## 核心能力

- **纯原生 SwiftUI 体验**：流式 Markdown + LaTeX 数学公式渲染（`SwiftMath`）、语法高亮代码块、连续工具调用自动折叠卡片、语音输入（系统识别 / 自定义 STT）与 TTS 朗读。
- **多 VPS 实例 + 多 Google 账号切换**：支持在侧边栏无缝切换多个 VPS 后端实例；单机内支持多 Google 账号隔离池切换与 App 内 OAuth 登录，额度耗尽时可**保留当前会话一键换号续接**。
- **最高 100MB 原生流式上传**：纯 UIKit 原生文件选择器（单击即选、无阻塞）、系统「分享 → 用 Antigravity 打开」导入、相册/相机智能压缩，直连后端 `application/octet-stream` 分片流式上传。
- **系统级生态集成**：灵动岛（Live Activity）实时任务进度、桌面小组件（Widget）、Face ID 应用锁、Siri 快捷指令（App Intents）与 DeepLink。
- **完整 Agent 控制台**：推理强度（`effort`）、执行模式（`mode`）、MCP 服务管理、环境变量、定时任务（Cron）、全局记忆与技能市场。

---

## 全新 VPS 服务端部署

本客户端需要连接运行在 Linux VPS 上的服务端 **`agy-web`**（配套私有仓库：[`Pinevu/agy-web`](https://github.com/Pinevu/agy-web)）。

在一台全新 Debian / Ubuntu VPS 上只需两条命令即可完成部署（自动安装 `agy` CLI、Python 可选依赖、systemd 服务、Nginx 反向代理与 HTTPS 证书）：

```bash
git clone https://github.com/Pinevu/agy-web.git /opt/agy-web
bash /opt/agy-web/install.sh \
  --name my-vps \
  --port 8899 \
  --domain agy.example.com \
  --certbot
```

部署完成后，在 App 侧边栏点击 **实例管理 → 添加实例**，填入新域名与 `/opt/agy-web/.password` 中的密码即可立即使用，并在侧边栏底部 **账号管理** 中直接完成 OAuth 登录。

---

## 构建 iOS IPA

### 方式一：GitHub Actions 云端自动构建（推荐）

推送代码到 `main` 分支，或在仓库 **Actions → Build Native IPA → Run workflow** 手动触发，约 2–3 分钟即可在 Artifacts 下载未签名的 `Antigravity-*.ipa`。

### 方式二：macOS 本地编译

```bash
brew install xcodegen
xcodegen generate
open Agy.xcodeproj
```

### 签名与安装

- **自签工具**：可直接将未签名 IPA 导入 AltStore / SideStore / Feather / ESign 等工具签名安装。
- **Linux / macOS 命令行 `zsign` 重签**（若证书不包含小组件扩展 ID，可先移除 `Payload/Agy.app/PlugIns/`）：

```bash
zsign -k cert.p12 -p <密码> -m profile.mobileprovision -b <你的BundleID> -z 9 -o Antigravity-signed.ipa Antigravity.ipa
```

---

## 目录结构

```text
├── Agy/            # iOS 主应用源码（SwiftUI / Views / State / Core / Intents）
├── AgyWidget/      # WidgetKit 桌面小组件与灵动岛（Live Activity）
├── Shared/         # 主应用与小组件共享数据模型与 App Group 存储
├── project.yml     # XcodeGen 工程描述文件
├── scripts/        # IPA 瘦身等构建脚本
└── .github/        # GitHub Actions 语法检查与 IPA 自动构建工作流
```
