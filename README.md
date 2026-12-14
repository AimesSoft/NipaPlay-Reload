<div align="center">
  <div style="display: flex; align-items: center; justify-content: center;">
    <img src="https://github.com/user-attachments/assets/5366a99f-8906-4198-b2cf-2553252c0fb4" width="100px" style="margin-right: 20px;" alt="Logo">
    <img src="icons/new-icon-win.png" width="100px" alt="Icon">
  </div>

# NipaPlay-Reload

<img src="https://count.getloli.com/get/@nipaplay?theme=moebooru" alt="访问统计" />

<br>

![GitHub release](https://img.shields.io/github/v/release/aimessoft/nipaplay-reload?style=flat-square&color=blue)
![GitHub downloads](https://img.shields.io/github/downloads/aimessoft/nipaplay-reload/total?style=flat-square&color=green)
![Platform support](https://img.shields.io/badge/platform-Windows%20%7C%20macOS%20%7C%20Linux%20%7C%20Android%20%7C%20iOS%20%7C%20tvOS%20%7C%20HarmonyOS-lightgrey?style=flat-square)
![License](https://img.shields.io/github/license/aimessoft/nipaplay-reload?style=flat-square)
[![NipaPlay Next 技术报告 DOI](https://img.shields.io/badge/报告_DOI-10.5281%2Fzenodo.24364872-blue?style=flat-square)](https://doi.org/10.5281/zenodo.24364872)

<br>

<img src="https://star-history.dera.page/svg?repos=aimessoft/nipaplay-reload&type=Date&theme=moebooru" alt="Star History Chart" width="80%">
</div>

<div align="center">
  <h3>
    一个现代化的跨平台视频播放器应用
  </h3>
  <p>
    支持 Windows、macOS、Linux、Android、iOS，并提供 tvOS 与 HarmonyOS 构建。
    <br>
    打造您的个人媒体中心，享受极致的追番体验。
  </p>
</div>

---

## 核心亮点

NipaPlay 不仅仅是一个播放器，更是您的二次元媒体管家：

* **全平台支持**：无论是在电脑还是手机上，体验始终如一。
* **强大的弹幕系统**：自动匹配网络弹幕，支持弹弹play，让看番不再孤单。
* **媒体库集成**：支持 Emby、Jellyfin、SMB、WebDAV，轻松挂载远程资源。
* **番剧管理**：同步 Bangumi 观看进度，查看新番时间表，打分评论一站式搞定。
* **现代 UI**：清爽的浅色/深色界面，支持自动黑夜模式，美观与易用并重。

## 应用截图

<details>
<summary><b>点击展开查看更多截图</b></summary>

<div align="center">
  <table style="border: none;">
    <tr>
      <td align="center" style="border: none;">
        <img src="others/主页.png" width="100%" alt="主界面">
        <br><b>主界面</b>
      </td>
      <td align="center" style="border: none;">
        <img src="others/播放界面.png" width="100%" alt="播放界面">
        <br><b>播放界面</b>
      </td>
    </tr>
    <tr>
      <td align="center" style="border: none;">
        <img src="others/新番详情界面.png" width="100%" alt="番剧详情">
        <br><b>番剧详情界面</b>
      </td>
      <td align="center" style="border: none;">
        <img src="others/流媒体详情页面.png" width="100%" alt="流媒体详情">
        <br><b>流媒体详情页面</b>
      </td>
    </tr>
    <tr>
      <td align="center" style="border: none;">
        <img src="others/媒体库界面.png" width="100%" alt="媒体库">
        <br><b>媒体库界面</b>
      </td>
      <td align="center" style="border: none;">
        <img src="others/库管理界面.png" width="100%" alt="库管理">
        <br><b>库管理界面</b>
      </td>
    </tr>
  </table>
  <img src="others/播放界面-UI展示.png" width="80%" alt="UI展示">
  <br><b>播放界面 UI 展示</b>
</div>

</details>

## 下载安装

支持 **Windows (x64)**、**Linux (amd64/arm64)**、**macOS (Intel/Apple Silicon)**、**Android** 和 **iOS**；Windows ARM64、tvOS 和 HarmonyOS 的可用构建状态请查看 [平台矩阵](Documentation/platform-matrix.md)。

### 快速下载

- **GitHub Releases (推荐)**: [下载最新版本](https://github.com/AimesSoft/nipaplay-reload/releases)

- **iOS (App Store)**:

  <a href="https://apps.apple.com/cn/app/nipaplay/id6751284970" target="_blank" rel="noopener noreferrer">
  <img src="https://tools.applemediaservices.com/api/badges/download-on-the-app-store/black/zh-cn?size=250x83&releaseDate=1738800000" width="200" alt="Download on the App Store"/>
  </a>

- **Windows (Microsoft Store)**:

  <a href="https://apps.microsoft.com/detail/9nmr8clq0gcr?referrer=appbadge&mode=full" target="_blank"  rel="noopener noreferrer">
  <img src="https://get.microsoft.com/images/zh-cn%20dark.svg" width="200"/>
  </a>

- **Linux（Spark Store 星火应用商店）**

  <a href="https://spk-resolv.spark-app.store/?spk=spk://store/video/nipaplay" target="_blank"  rel="noopener noreferrer">
  <img src="http://spk-json.spark-app.store/install-from-spark-store.png" width="200"/>
  </a>

  
### 包管理器安装

#### macOS (Homebrew)

```bash
brew tap AimesSoft/nipaplay-reload
brew install --cask nipaplay-reload
```

#### Arch Linux (AUR)

从 AUR 下载 二进制包 [`nipaplay-reload-bin`](https://aur.archlinux.org/packages/nipaplay-reload-bin) 或源码包 [`nipaplay-reload`](https://aur.archlinux.org/packages/nipaplay-reload)：

```bash
yay -S nipaplay-reload-bin
```
或
```bash
yay -S nipaplay-reload
```

> **⚠️ 安全警告**
> Arch Linux AUR 中的 `misuzu-music-bin` 包已被恶意用户接管，**请勿安装**。

#### Gentoo Linux

```bash
ebuild gentoo/media-video/nipaplay-bin/nipaplay-bin-1.8.11.ebuild merge
```


## NipaPlay Next · Developer Preview

> [!CAUTION]
> **⚠️ 高风险实验性软件 · 仅供具备相关技术经验的用户测试**
>
> NipaPlay Next 2.0 是一项探索 Agentic Software 的
> 实验性项目，目前不面向普通用户。
>
> Next 引入具有完整用户级系统权限的 AI Agent。
> 启用后，Agent 可以在当前账户权限范围内：
>
> - 读取、修改、覆盖和删除媒体库之外的文件；
> - 执行程序、访问网络及使用已有账号登录状态；
> - 通过 Mesh 调用其他设备的能力，并在额外授权后执行远程程序。
>
> Agent 可能因模型误判、软件缺陷或外部恶意内容作出错误操作。
> **这些操作可能造成不可恢复的数据丢失、隐私泄露或其他损失，
> 且不一定每次执行前都会要求用户确认。**
>
> **我们强烈建议仅在隔离的测试环境中使用，
> 不要在存有唯一重要数据的主力电脑或生产环境中启用。**
>
> 如果你不具备必要的系统管理和数据恢复能力，
> 请使用稳定的 **NipaPlay Classic**。

### 关于 NipaPlay Next

NipaPlay Next 探索一种不同的软件交互方式：

用户通过自然语言表达意图，AI Agent 根据实际环境
查询信息、选择工具并执行操作，执行结果直接呈现在
媒体库、播放器、书架和其他图形界面中。

Next 还引入个人 Git Harness、跨设备 Mesh、
可扩展的 Agent 工具及持久任务系统。

这是一次关于 Agentic Native Software 的公开实验，
其行为、可靠性和安全边界仍在持续研究和验证中。

### 研究与引用

技术报告《Mechanism in the Host, Judgment in the Agent》以 NipaPlay Next 为例，记录了播放器如何与梨花分工，以及梨花在识别媒体文件、匹配剧集和维护媒体库时的实际表现。

[研究站](https://aimes-soft.com/research/) · [报告全文与 BibTeX 引用](https://aimes-soft.com/research/tr-2026-01/) · [DOI 10.5281/zenodo.24364872](https://doi.org/10.5281/zenodo.24364872)

### 参与开发者预览

当前版本为 **2.0.0-alpha.8 · Developer Preview**。Alpha 8 修复 Alpha 7 中 SMB 视频无法播放和 Windows 上 MDK 硬解泄漏显存的问题；梨花可以一步把新下载的文件入库为作品的某一集，启动时不再重扫全部文件；聊天框新增斜杠命令，播放内核更新到 Erika 0.3.9。

- [Alpha 8 下载与发行说明](https://github.com/AimesSoft/NipaPlay-Reload/releases/tag/v2.0.0-alpha.8)
- iPhone、iPad、Apple TV：[TestFlight 公开测试](https://testflight.apple.com/join/4JMh3t44)
- [Next 使用文档](https://github.com/AimesSoft/NipaPlay-Reload/blob/next/docs/next/README.md)：从安装、配置梨花到第一次使用，以及日常使用、进阶和排障
- [下载与开启 Next](https://github.com/AimesSoft/NipaPlay-Reload/blob/next/docs/next/start/install.md) · [配置梨花](https://github.com/AimesSoft/NipaPlay-Reload/blob/next/docs/next/start/setup-nipa.md)
- [常见问题](https://github.com/AimesSoft/NipaPlay-Reload/blob/next/docs/next/help/faq.md) · [已知问题](https://github.com/AimesSoft/NipaPlay-Reload/blob/next/docs/next/help/known-issues.md)
- [开发者文档](https://github.com/AimesSoft/NipaPlay-Reload/blob/next/docs/next/development/README.md)

## 功能列表

### 播放体验

* **内核支持**：自研 [Erika](https://github.com/AimesSoft/liberika) 内核（Rust，按平台使用 Metal、D3D11、WGPU 或 Vulkan）、FVP (libmdk)、Media Kit（libmpv）和 Video Player。详见 [平台矩阵](Documentation/platform-matrix.md) 与 [播放器内核说明](Documentation/player-kernels.md)。Erika 也可以用在你自己的项目里：Flutter 用 [erika_flutter](https://pub.dev/packages/erika_flutter)，浏览器用 [@aimessoft/liberika-web](https://www.npmjs.com/package/@aimessoft/liberika-web)。
* **视频支持**：本地播放、Emby/Jellyfin/SMB 流媒体、WebDAV 挂载。
* **画质增强**：支持 Anime4K 超分、CRT 着色器效果。
* **音频控制**：多音轨切换、倍速播放。
* **种子下载器**：支持种子文件下载，轻松获取网络资源。

* **AI 防剧透**：智能识别并遮挡可能造成剧透的内容，追番更安心。

### 弹幕与字幕

* **弹幕**：滚动/顶底弹幕、轨迹记忆、防遮挡、本地挂载 (xml/json)。
* **字幕**：ASS/SRT 格式、多轨切换、样式自定义、本地挂载。

### 番剧与同步

* **Bangumi**：进度同步、评分、评论。
* **新番表**：每日更新提醒，按周分类。
* **数据备份**：历史记录同步、多设备远程访问。

### 个性化

* **主题**：亮色/暗色切换、自定义背景图。
* **操作**：自定义快捷键、适配平板/电视布局。

### 技术架构

* **JS 插件系统**：支持通过 JavaScript 编写插件，灵活扩展播放器功能。
* **Rust+Dart 混合架构**：核心模块采用 Rust 实现高性能计算，与 Dart 层无缝协作。

## 文档与支持

* **[完整使用文档](Documentation/index.md)**：安装配置、Emby 连接教程、故障排查。
* **[贡献者指南](CONTRIBUTING_GUIDE/00-Introduction.md)**：如何参与开发、添加新功能。
* **[Apple TV 开发指南](docs/TVOS_DEVELOPMENT.md)**：独立 tvOS Flutter SDK、模拟器构建与当前能力边界。
* **反馈问题**：请在软件内的“开发者选项”中导出日志，或在 GitHub Issues 中提交。

## 技术栈

本项目基于 **Flutter** 构建，使用了以下核心技术：

| 类别 | 技术/库 |
| :--- | :--- |
| **核心框架** | Flutter, Dart |
| **播放引擎** | Erika（自研 Rust）、FVP（MDK）、Media Kit（libmpv）、Video Player |
| **UI/UX** | Material Design, Glassmorphism, Hugeicons |
| **状态管理** | Provider |
| **数据存储** | SQLite, SharedPreferences |
| **网络 API** | Dio/Http, Bangumi API, 弹弹play API |
| **插件系统** | JS 插件 (JavaScript Runtime) |
| **原生模块** | Rust (FFI), Dart FFI |

## 开发计划 (Roadmap)

- [x] 评论区功能完善
- [x] 视频片段导出 (GIF)
- [x] 内置下载器及远程控制
- [x] 在线 URL 播放优化
- [ ] Webview 弹幕刮削
- [ ] 补帧功能 (SVP/Other)
- [x] macOS HDR 支持（Erika 内核 EDR 原生 + Media Kit）
- [ ] 跨平台 HDR 和杜比视界支持（Windows/Linux/Android）
- [ ] Vision Pro 移植
- [ ] HarmonyOS 商店发行版
- [x] Apple TV（tvOS）开发者预览构建

## 赞助与鸣谢

如果这个项目对您有帮助，欢迎赞助以支持服务器运行和后续开发！

<div style="display: flex; gap: 20px;">
  <a href="https://afdian.com/a/irigas" target="_blank">
    <img src="others/爱发电.jpg" height="150px" alt="爱发电">
  </a>
  <img src="others/赞赏码.jpg" height="150px" alt="微信赞赏">
</div>

### 鸣谢

感谢以下贡献者和支持者：
EmoSakura, Mr.果仁, 姬田诗乃, 微光, 大祥老师, 卡拜, JMT, 无之将, 博易伯伯, 千葉あおい, Kean, SKYWOW, 爱跑步的男孩, Bassman, 银蓝_Yl, 小石絹代, 泉こなた

### 看板娘 

[Pixiv Artwork](https://www.pixiv.net/artworks/130349456) (作者 MCDFsteve)

---

<div align="center">
  <sub>Made with ❤️ by the NipaPlay Team</sub>
</div>
