# KTake · 跨平台离线 AI 录唱与短视频创作工作台

<p align="center">
  <strong>点歌即唱实时伴奏提取 · 屏幕实时捕获即唱 · 本地与网盘曲库直连 · 四端通用插件生态 · 一键修音混音与短视频直出</strong>
</p>

<p align="center">
  <a href="https://github.com/rifflelin/ktake/releases/tag/v1.0.2"><img alt="Version" src="https://img.shields.io/badge/release-v1.0.2-ff4e8a" /></a>
  <a href="https://afdian.com/a/rifflelin"><img alt="Sponsor on Afdian" src="https://img.shields.io/badge/%E7%88%B1%E5%8F%91%E7%94%B5-%E6%94%AF%E6%8C%81%E4%BD%9C%E8%80%85-946ce6" /></a>
  <a href="https://ko-fi.com/rifflelin"><img alt="Support on Ko-fi" src="https://img.shields.io/badge/Ko--fi-Support%20Author-FF5E5B?logo=ko-fi&logoColor=white" /></a>
  <img alt="License" src="https://img.shields.io/badge/license-All%20Rights%20Reserved-red" />
  <img alt="macOS" src="https://img.shields.io/badge/macOS-14%2B-000000?logo=apple" />
  <img alt="iOS" src="https://img.shields.io/badge/iOS-16%2B-007AFF?logo=apple" />
  <img alt="Android" src="https://img.shields.io/badge/Android-8.0%2B%20(API%2026)-3DDC84?logo=android&logoColor=white" />
  <img alt="Windows" src="https://img.shields.io/badge/Windows-10%2F11%20x64-0078D6?logo=windows" />
</p>

**KTake v1.0.2** 是一款面向翻唱爱好者、居家练唱与短视频音乐创作者的跨平台离线录唱工作台，完整覆盖 **macOS、Windows、iOS、Android（含 TV 投屏端）** 平台。核心音频与视频处理——包括 **智能离线伴奏提取、边播边提实时消音、屏幕实时捕获伴唱、高保真升降调、低延迟人声耳返、自动修音混音、实时音准打分与对嘴型短视频导出**——默认均在设备本机离线完成，无需强制上传云端、无订阅限制。

> **下载与仓库说明**：四端最新 **v1.0.2** 完整预编译安装包请直接前往 **[GitHub Releases (v1.0.2)](https://github.com/rifflelin/ktake/releases/tag/v1.0.2)** 下载；本公开仓库保留 macOS 端参考源码供个人学习。本项目采用 **保留所有权利（All Rights Reserved）** 许可，仅限个人非商业学习与使用，严禁商用及任何形式的二次分发，详见 [LICENSE](LICENSE)。

---

## 📦 v1.0.2 四端安装包下载

前往 **[GitHub Releases (v1.0.2)](https://github.com/rifflelin/ktake/releases/tag/v1.0.2)** 直接下载对应平台安装包：

| 平台 | 安装包 | 大小 | 系统要求与说明 | SHA-256 |
| --- | --- | :---: | --- | --- |
| **macOS** | [`KTake-1.0.2-macOS-universal.dmg`](https://github.com/rifflelin/ktake/releases/download/v1.0.2/KTake-1.0.2-macOS-universal.dmg) | `234 MB` | **macOS 14+**，Apple Silicon / Intel 通用版，内置离线双轨伴奏引擎、多格式 KTV MV 支持与 GarageBand 模板；首次打开如提示未公证请参考 [Apple 打开说明](https://support.apple.com/zh-cn/102445) | `9c44015dcad988aad7849768149c4cd1b840c164af407e473291d85dc5b91026` |
| **Windows** | [`KTake-1.0.2-Windows-x64-Setup.exe`](https://github.com/rifflelin/ktake/releases/download/v1.0.2/KTake-1.0.2-Windows-x64-Setup.exe) | `471 MB` | **Windows 10/11 x64**，Inno Setup 6 标准安装程序（支持无缝覆盖升级），内置原生低延迟 WASAPI / ASIO 音频引擎、离线双轨伴奏引擎与 PCVR 3D KTV 包厢 | `4d89f228c46abedf6511c565110f6cab75d8979b0ec0d218ef10635649388eea` |
| **Android** | [`KTake-1.0.2-Android.apk`](https://github.com/rifflelin/ktake/releases/download/v1.0.2/KTake-1.0.2-Android.apk) | `110 MB` | **Android 8.0+ (arm64-v8a)**，安装包瘦身 `-61 MB`（移除未用闭源库），全机型硬件加速双模离线引擎、多格式 KTV MV 与 KTake Cast 投屏，支持从旧版直接覆盖升级 | `d456ac5322c01d3dbf699a017ddd8470d2b2442d87139e0003ce00eda6cf5c27` |
| **Android TV** | [`KTake-1.0.2-Android-TV.apk`](https://github.com/rifflelin/ktake/releases/download/v1.0.2/KTake-1.0.2-Android-TV.apk) | `18 MB` | **Android TV 8.0+ (arm64-v8a / armeabi-v7a)**，轻量级纯流式 KTake Cast 电视接收端 + 原生 C++ AAudio 低延迟无线麦扩音 | `3a15b426850259143f7d62d9b3052298c86308043827a4d8bbd587f308a91056` |
| **iOS** | [`KTake-1.0.2-iOS-unsigned.ipa`](https://github.com/rifflelin/ktake/releases/download/v1.0.2/KTake-1.0.2-iOS-unsigned.ipa) | `57 MB` | **iOS 16.0+**，ARM64 未签名 IPA，内置端侧离线伴奏引擎与纯 Swift MKV/FLV 多音轨 KTV MV 支持，可通过 AltStore / Sideloadly / 巨魔 / Xcode 自签安装 | `459bcae6432d237a49a4d9f956a2b3b4c55ba176df025ef1822305a9fc1dbade` |

---

## 🆕 v1.0.2 本次更新

- **全四端多格式 KTV MV 与自带原伴唱支持**：全面支持 `.mkv / .mpg / .vob / .ts / .flv / .webm` 等多格式 MV（macOS / iOS 内置纯 Swift 无损封装引擎，零额外依赖、解决 B 帧与首帧黑屏问题），自动识别内置双音轨与左右声道原伴唱并开放极简「互换原伴唱」入口，保护「删除已提取伴奏」不误删 MV 自带伴奏。
- **全四端自适应分轨压缩存储（最高减重 ~90%）**：按源音频品质全自动选择无损 `.flac` 或 `.m4a` 分轨归档，桌面双轨仅存单份参考人声，升级高品质后自动回收未引用的极速轨。
- **Windows 原生超低延迟 WASAPI / ASIO 音频引擎 & 桌面应用捕获升级**：Focusrite 等专业声卡自动切入 ASIO（~6 ms 往返），普通设备自动走低延迟 WASAPI；支持屏幕捕获最小化窗口后台无焦点展开、浏览器全设备解静音自愈、PCVR 3D 控制台与防断续同步；自填词录音支持在回听页切换歌词版本。
- **全四端 Ed25519 签名端内更新 + Android 瘦身 `-61 MB` + 四端实机视觉与交互精修**：新增 `ktake-update.rosewoodrin.com` 签名更新通道；Android 移除 170 MB 未使用闭源库、APK 降至 `110 MB`；桌面非全屏 MV 歌词瘦身为紧凑 2 行并支持隐藏歌词；修复 iOS 舞台按钮点击热区与四端多处英文界面细节。

---

## 🌟 v1.0.2 四大核心亮点

### 1. ⚡ 点歌即唱，不用再等，不用再懂模型
- **智能自动选模 · 边播边提自适应预缓冲**：点按 **「伴奏」** 即刻开唱，无需弹窗纠结模型选择。系统根据设备实测算力自动选用可流畅实时运行的最高音质模型；高性能设备首块即开、秒开伴唱，算力较弱设备自动预缓冲至安全水位，拖动进度条或点选任意歌词句自动优先抢算目标乐段，后台算完永久本地缓存。
- **桌面端一次提取双轨秒切（带和声 ↔ 纯伴奏）**：macOS 与 Windows 旗舰引擎升级为双轨统一架构，安装包体积大幅瘦身；**一次提取同时产出并永久缓存「高品质带和声」与「纯伴奏」两套分轨**，两版本间 0 ms 瞬时切换，无需重复计算。
- **四端统一「0%–100% 原唱导唱滑块」**：无论是已提取伴奏、边播边提还是屏幕实时捕获，同一条滑块即可无级调节原唱导唱比例（练歌开 20%–30% 跟唱，录歌拉到 0% 纯伴奏；点按两端一键瞬切），全程完整兼容 `±6` 半音无损升降调与 MV 同步。
- **全机型双档自研极速引擎自动兜底**：内置双档轻量化离线引擎，启动后台静默探测 GPU / 神经引擎 / CPU 实测吞吐并自动匹配，老旧机型与纯 CPU 轻薄本同样稳定流畅；同时保留可选的 **MVSEP 云端分离**（在设置填入个人 Token 即可使用）。

### 2. 🎬 看到什么，就唱什么 · 屏幕实时捕获 × AI 消音（macOS / Windows）
- **无边框画面直投主舞台**：原生捕获任意浏览器标签页、音乐软件或视频窗口画面与系统音频，无遮挡投射至 KTake 舞台中央（macOS 自动单应用静音原软件防止双声重叠）。
- **无需下载与转码，打开即唱即录**：网页 MV、演唱会 Live 即选即消音，实时兼容 `0%–100%` 导唱滑块与 `±6` 半音升降调；点击 **「开始录音」** 后才同步录制干声、伴奏与画音对齐后的原画面，作品可直接带画面回听并导出混音 MP4。

### 3. 🎙️ 从干声到成品短视频，一台设备全离线一步到位
- **录音棚级自动修音与混音 v2（全离线）**：人声频谱自适应 5 段均衡 + 音高自适应低切 + 双级压缩 + 真分频动态去齿音 + Mid/Side 动态伴奏中置让位 + 保留自然颤音的轮廓修音（清辅音/齿音直通保护，告别电音感与爆音）。
- **修音结果持久化 & 单点实时开关试听**：自动混音与修音结果自动落盘保存、重开秒恢复；点击任意修音点位直达试听，**不暂停播放即可单独取消或恢复任意一处修音**，同步作用于 WAV 与短视频导出。
- **A–B 片段补录自动对齐**：唱劈一句无需整首重录，回听页直接看画面/歌词/波形框选乐句重录，自动对齐并平滑衔接，原始干声 WAV 完整保留。
- **四态互动舞台、全屏 MV 与一站式分享导出**：支持 **流光舞台**、**花小梨对嘴型**、**照片模式**（纯照片或 7 种趣味嘴型）、**MV 伴唱**（视频与屏幕捕获画面中支持自由拖拽缩放或移除挂件，四端均支持沉浸式全屏）；导出页提供**实时音画预览**，支持 **720p / 1080p（9:16 / 1:1 / 16:9 / 原视频画面）MP4 短视频、M4A、混音/纯干声 WAV**（提供「显示歌名与歌手」与「显示歌词注音」开关，画面干净无底部进度条遮挡），macOS 专属支持分轨 WAV 与 **GarageBand `.band` 工程**导出。

### 4. 📂 曲库完全归你，本地 + 网盘 + 四端通用插件自由扩展
- **本地曲库零拷贝实时监听 & 双语/注音歌词全面升级**：桌面端绑定本地文件夹默认**零拷贝直连引用**（不占双倍空间），全四端支持多文件拖拽 / 移动端系统分享批量入库、同曲音视频自动合并为 MV、KTV 拼音首字母检索与千首级大曲库 60fps 流畅浏览；内置融合式在线歌词搜索（自动优先逐字时间轴歌词）、粤语/双语自动上下双行呈现、**日语歌自动生成罗马音与统一「歌词注音」开关**（与主词 1:1 字号清晰排布）。
- **个人云盘与私有曲库原生直连**：全四端开箱支持 **WebDAV（NAS / Alist）**、**Subsonic / Navidrome** 与 **百度网盘内置网页一键登录**（扫码 / 账号密码 / 短信直登，自由浏览全盘目录、点唱按需缓存并自动同步同名 `.lrc`）。
- **100% 纯净中立核心 + 四端通用插件中心**：零预装第三方内容源；全四端统一支持纯前端 **`js_web` 通用插件包（`.zip`）**，桌面端拖入即装、移动端系统分享即装，一份插件四端通用。第三方开发者可前往 **[KTake Plugin SDK](https://github.com/rifflelin/ktake-plugin-sdk)** 查看插件开发文档与脚手架（无需 KTake 源码即可独立开发调试插件）。
- **精致多主题、多语言与沉浸免打断体验**：内置 **经典 / 暗黑 / 洁白** 三套视觉主题与 **简体中文 / 繁體中文 / English** 全界面实时切换；播放或录唱期间，任何后台云盘缓存或导入操作均静默入库绝不打断舞台；独立返听「人声音效」总开关（关闭即 100% 原始干声旁路，完美兼容外置直播声卡与机架软件）+ 6 套统一标准人声预设 + 内置新版本更新提醒。

---

## 四端能力全景对比

| 功能模块 | macOS（SwiftUI） | Windows（Electron） | iOS（SwiftUI） | Android（Kotlin + Compose） |
| --- | :---: | :---: | :---: | :---: |
| **智能离线伴奏提取（边播边提）** | ✅ 双轨旗舰 + 双档极速 | ✅ 双轨旗舰 + 双档极速 | ✅ 带和声 / 纯伴奏 / 极速 | ✅ 带和声 / 纯伴奏 / 极速 |
| **全模式统一导唱滑块（0%–100%）** | ✅ 0 ms 无级调节 | ✅ 0 ms 无级调节 | ✅ 0 ms 无级调节 | ✅ 0 ms 无级调节 |
| **屏幕实时捕获 × AI 消音伴唱** | ✅ ScreenCaptureKit + 单应用静音 | ✅ DXGI + WASAPI Loopback | —（桌面专属） | —（桌面专属） |
| **本地曲库监听 / 拖拽 / 系统分享入库** | ✅ 零拷贝监听 + 批量拖拽 | ✅ 零拷贝监听 + 批量拖拽 | ✅ 媒体扫描 + 系统分享 | ✅ 媒体扫描 + 系统分享 |
| **云端曲库（百度网盘 / WebDAV / Subsonic）** | ✅ 网页一键登录 + 直连 | ✅ 网页一键登录 + 直连 | ✅ 网页一键登录 + 直连 | ✅ 网页一键登录 + 直连 |
| **插件管理中心（四端通用 `.zip`）** | ✅ `js_web` / HTTP / CLI / Web | ✅ `js_web` / HTTP / CLI / Web | ✅ `js_web` / HTTP + 分享安装 | ✅ `js_web` / HTTP + 分享安装 |
| **高质量无损升降调（±6 半音）** | ✅ Signalsmith Stretch | ✅ Signalsmith Stretch | ✅ Signalsmith Stretch | ✅ Signalsmith Stretch |
| **低延迟耳返 + 人声音效旁路 + 6 套预设** | ✅ AVAudioEngine | ✅ AudioWorklet | ✅ AVAudioEngine | ✅ AAudio 全双工 |
| **自动修音与混音 v2 + 单点开关 + A–B 补录** | ✅ | ✅ | ✅ | ✅ |
| **双语/注音上下双行 + 日语自动罗马音** | ✅ 统一「歌词注音」开关 | ✅ 统一「歌词注音」开关 | ✅ 统一「歌词注音」开关 | ✅ 统一「歌词注音」开关 |
| **四态互动舞台 + 自由挂件 + 全屏 MV** | ✅ | ✅ | ✅ 含横屏全屏 | ✅ 含横屏全屏 |
| **实时预览导出 MP4 / M4A / WAV** | ✅ AVAssetWriter | ✅ Canvas + FFmpeg | ✅ AVAssetWriter | ✅ MediaCodec |
| **GarageBand `.band` / 弹唱跟弹** | ✅ | — | — | — |
| **PCVR 3D KTV 包厢（WebXR / OpenXR）** | — | ✅ PICO 4 / 桌面 3D 预览 | — | — |
| **KTake Cast 电视投屏 & 手机无线麦** | — | — | — | ✅ 手机投屏 + Android TV 接收端 |
| **经典 / 暗黑 / 洁白三主题 + 简繁英三语** | ✅ | ✅ | ✅ | ✅ |

---

## 5 步快速上手

1. **导入或直连曲库**：拖入/分享本地音视频与 `.lrc` 歌词、绑定本地文件夹或百度网盘/NAS 私有云、按需安装第三方插件，或在桌面端直接开启 **「屏幕实时捕获」** 看到什么唱什么。
2. **一键开伴奏与导唱调节**：点击 **「伴奏」** 即可自动启用合适模型边播边提；通过舞台底部滑块在 `0% 纯伴奏` ↔ `100% 原唱` 间无缝调节。
3. **调音域与练唱**：使用 `±6` 半音无损升降调、同步扫光歌词（含双语/日语罗马音注音）、实时音准轨道、A–B 循环与「填词模式」高效练唱。
4. **戴耳机录唱**：启用麦克风与低延迟返听，按需选择人声音效预设（使用外置声卡或机架时可一键关闭返听人声音效），录制纯净干声。
5. **修音、补录与分享**：在「作品 / 我的录音」中一键**自动修音与混音**、单点复核修音点位或对唱劈乐句做片段补录，预览确认后直接导出 **720p / 1080p 短视频 MP4、M4A/WAV** 或（macOS）**GarageBand `.band` 工程**。

---

## 插件开发与参考源码

- **第三方插件开发**：无需获取 KTake 源码，直接访问 **[KTake Plugin SDK](https://github.com/rifflelin/ktake-plugin-sdk)** 获取 TypeScript 类型定义、本地调试器、一键打包工具与四端通用 `js_web` 模板。
- **macOS 参考源码**：本仓库包含 macOS 端 SwiftUI 与音频 DSP 参考源码（`Sources/`）及 Signalsmith Stretch 依赖（`ThirdParty/signalsmith-stretch/`）；各平台完整预编译安装包（含离线模型权重与打包模板）均通过 **[GitHub Releases](https://github.com/rifflelin/ktake/releases)** 官方发布。

---

## ☕ 支持作者

KTake 目前完全免费开放给个人使用，无云端订阅限制。如果这个工具帮你省下了找伴奏、录歌和剪辑的时间，欢迎给仓库点个 **Star ⭐**，也可以通过爱发电或 Ko-fi 自愿请作者喝杯咖啡，支持四端持续维护：

- **爱发电赞赏（国内 · 微信 / 支付宝）**：**[https://afdian.com/a/rifflelin](https://afdian.com/a/rifflelin)**
- **Ko-fi 赞赏（海外 · PayPal / 信用卡）**：**[https://ko-fi.com/rifflelin](https://ko-fi.com/rifflelin)**

> **说明**：爱发电与 Ko-fi 仅为纯自愿赞赏，不对应任何软件授权、付费解锁功能或商业服务承诺；软件全部功能对所有个人用户一致免费开放。

---

## 离线隐私、免责与开源许可说明

- **本地离线优先与隐私**：默认内置的伴奏分离、升降调、耳返、修音混音与音视频导出均在用户设备本机离线完成，软件不设官方云端服务器，也不会主动上传你的录音干声或个人曲库。联网仅用于检查版本更新、公开歌词/元数据辅助查询，以及用户主动配置并触发的第三方服务（例如：用户自填个人 API Token 选用 **MVSEP 云端分离** 时，待分离音频会直接上传至第三方 `mvsep.com` 完成云端分离；以及用户主动连接的个人网盘或第三方插件。第三方服务的隐私条款由对应服务方负责，公开接口若发生变动恕不保证永久可用）。
- **纯工具免责声明**：KTake 仅为本地录唱与音频处理工具，软件本身及官方仓库不内置、不提供任何受版权保护的音乐或视频资源下载，请用户自行确保所导入素材具有合法使用权。
- **作者**：**木木花梨（rifflelin）** · [GitHub 主页](https://github.com/rifflelin/ktake) · [Bilibili · 木木花梨](https://space.bilibili.com/346356193) · [爱发电](https://afdian.com/a/rifflelin) · [Ko-fi](https://ko-fi.com/rifflelin)
- **官方渠道声明**：KTake 官方仅通过作者 GitHub（`https://github.com/rifflelin/ktake`）与 B 站主页（`https://space.bilibili.com/346356193`）发布，请勿在非官方渠道购买第三方换皮或二次打包版本。
- **[LICENSE](LICENSE)** — **保留所有权利（All Rights Reserved · Source-Available）**。`Copyright © 2026 木木花梨 (rifflelin). All Rights Reserved.` 本仓库源码与 Releases 安装包仅限个人非商业学习、自编译与使用；**未经作者书面授权，严禁任何形式的商业使用，以及收费或免费的二次分发/打包搬运**。商业授权合作请联系 `@rifflelin`。
- **[ThirdPartyNotices.txt](scripts/distribution/ThirdPartyNotices.txt)** — 全四端第三方开源组件与许可声明（含 MIT / Apache-2.0 / BSD / PSF / LGPL v2.1+ 完整清单）。
- **Windows 内置 FFmpeg（LGPL v2.1+）对应源码下载**：Windows 安装包以独立外部子进程方式调用未经修改的 LGPL v2.1+ 版 `ffmpeg.exe`（`FFmpeg N-129333-g7fdb4c2341` / `autobuild-2026-11-27-12-42`），对应精确源码与构建配方可直接下载：[FFmpeg 源码 `7fdb4c2341` (tar.gz)](https://codeload.github.com/FFmpeg/FFmpeg/tar.gz/7fdb4c2341)（[GitHub Commit](https://github.com/FFmpeg/FFmpeg/tree/7fdb4c2341)） · [FFmpeg-Builds 构建脚本 `autobuild-2026-11-27-12-42`](https://github.com/FFmpeg-Builds/FFmpeg-Builds/releases/tag/autobuild-2026-11-27-12-42)（[tar.gz](https://codeload.github.com/FFmpeg-Builds/FFmpeg-Builds/tar.gz/refs/tags/autobuild-2026-11-27-12-42)）；如上游链接失效，自发布日起 3 年内均可通过 [GitHub Issues](https://github.com/rifflelin/ktake/issues) 索取归档源码包。
