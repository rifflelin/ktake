# KTake · 跨平台离线 AI 录唱、专业调音与短视频创作工作台

<p align="center">
  <strong>点歌即唱自适应伴奏提取 · 棚级专业调音机架与 AU/VST3 宿主机 · 屏幕实时捕获即唱 · PCVR 豪华包厢与 OBS 透明直播挂件 · 本地与网盘曲库直连 · 一键修音混音与短视频直出</strong>
</p>

<p align="center">
  <a href="README.md"><strong>简体中文</strong></a> · <a href="README_EN.md">English</a> · <a href="FAQ.md">常见问题 FAQ</a> · <a href="CHANGELOG.md">更新日志</a>
</p>

<p align="center">
  <a href="https://github.com/rifflelin/ktake/releases/tag/v1.1.2"><img alt="Version" src="https://img.shields.io/badge/release-v1.1.2-ff4e8a" /></a>
  <a href="https://afdian.com/a/rifflelin"><img alt="Sponsor on Afdian" src="https://img.shields.io/badge/%E7%88%B1%E5%8F%91%E7%94%B5-%E6%94%AF%E6%8C%81%E4%BD%9C%E8%80%85-946ce6" /></a>
  <a href="https://ko-fi.com/rifflelin"><img alt="Support on Ko-fi" src="https://img.shields.io/badge/Ko--fi-Support%20Author-FF5E5B?logo=ko-fi&logoColor=white" /></a>
  <img alt="License" src="https://img.shields.io/badge/license-All%20Rights%20Reserved-red" />
  <img alt="macOS" src="https://img.shields.io/badge/macOS-14%2B-000000?logo=apple" />
  <img alt="Windows" src="https://img.shields.io/badge/Windows-10%2F11%20x64-0078D6?logo=windows" />
  <img alt="Android" src="https://img.shields.io/badge/Android-8.0%2B%20%26%20TV-3DDC84?logo=android&logoColor=white" />
  <img alt="iOS" src="https://img.shields.io/badge/iOS-16%2B-007AFF?logo=apple" />
</p>

**KTake v1.1.2** 是一款面向翻唱爱好者、居家练唱、歌唱主播与短视频音乐创作者的跨平台离线录唱工作台，完整覆盖 **macOS、Windows、Android、Android TV、iOS** 五大形态。所有核心音频与视频处理——包括 **离线伴奏提取与边播边提、棚级专业调音机架与第三方 AU/VST3 插件宿主机、屏幕实时捕获伴唱、高保真升降调、超低延迟人声耳返、自动修音混音、实时音准打分、外挂视频消音混搭 MV 与对嘴型短视频导出**——默认均在设备本机离线完成，无需强制上传云端、无订阅限制。

> **下载、交流与许可说明**：
> - 五端最新 **v1.1.2** 完整安装包请前往 **[GitHub Releases (v1.1.2)](https://github.com/rifflelin/ktake/releases/tag/v1.1.2)** 下载；
> - **官方分享交流 QQ 群：`1136427419`**（安装包同步、插件玩法交流与排障答疑）；常见问题请先查阅 **[FAQ.md](FAQ.md)**；
> - 本公开仓库包含 macOS 端参考源码（含 `ThirdParty/ktake-pro-dsp/` 棚级 DSP 核心与专业调音机架源码）供个人学习。本项目采用 **保留所有权利（All Rights Reserved · Source-Available）** 许可，仅限个人非商业学习与使用，严禁商用及任何形式的二次分发，详见 [LICENSE](LICENSE)。

---

## 📦 五端安装包下载（v1.1.2 · Windows v1.1.3 专项）

前往 **[GitHub Releases (v1.1.2)](https://github.com/rifflelin/ktake/releases/tag/v1.1.2)**（Windows 最新专项包前往 **[GitHub Releases (v1.1.3)](https://github.com/rifflelin/ktake/releases/tag/v1.1.3)**）下载对应平台安装包：

> 💡 **Windows `v1.1.3` 升级说明**：本版为 Windows 专项更新（`coreVersion` 升至 `1.1.3`，修复端内热更并外置 VRM 模型、升级 PCVR 零配置独立窗口与一键切独显），所有 `<= v1.1.2` Windows 用户请下载完整 `.exe` 覆盖安装（自动保留全部曲库、录音与设置）；升至 `v1.1.3` 后，未来 Windows 小版本将畅通走约 **1.4 MB** 端内轻量 `KTP1` 热更。其余四端（macOS / Android / Android TV / iOS）维持 `v1.1.2` 无需更新。

| 平台 | 安装包 | 大小 | 系统要求与说明 | SHA-256 |
| --- | --- | :---: | --- | --- |
| **macOS** | [`KTake-1.1.2-macOS-universal.dmg`](https://github.com/rifflelin/ktake/releases/download/v1.1.2/KTake-1.1.2-macOS-universal.dmg) | `235.4 MB` | **macOS 14+**，Apple Silicon / Intel 通用版，内置离线双轨伴奏引擎、棚级专业调音机架 + AUv2/AUv3 宿主机、多格式 KTV MV 与 GarageBand 模板；首次打开如提示未公证请参考 [FAQ](FAQ.md#q11macos-首次打开提示无法验证开发者--已损坏怎么办) 或 [Apple 说明](https://support.apple.com/zh-cn/102445) | `607c22437b27943c299e38eddf530a529de6df5a05c96f60ab7ee31ba949b2e1` |
| **Windows (v1.1.3)** | [`KTake-1.1.3-Windows-x64-Setup.exe`](https://github.com/rifflelin/ktake/releases/tag/v1.1.3) | `484.0 MB` | **Windows 10/11 x64**，Inno Setup 6 标准安装程序（`v1.1.3` 专项：PCVR 零配置独立窗口/一键切独显/OpenXR 预检、永久修复端内热更并外置 VRM 瘦身至 ~1.4 MB；支持无缝覆盖升级），内置原生超低延迟 WASAPI / ASIO 引擎、棚级专业调音机架 + 64 位 VST3 宿主机、离线双轨引擎、PCVR 5 包厢、OBS 直播挂件与 VRChat 推流 | `cf08a8ad96a0e3a691da72d44573f0526f800c489de7cb24f5df6a0237ee31ca` |
| **Android** | [`KTake-1.1.2-Android.apk`](https://github.com/rifflelin/ktake/releases/download/v1.1.2/KTake-1.1.2-Android.apk) | `93.2 MB` | **Android 8.0+ (`arm64-v8a`)**，R8 Release 全机型硬件加速离线引擎、原生 C++ AAudio 低延迟专业调音机架、长录音稳定性根治、O(1) 流式防 OOM 导出、多格式 KTV MV 与 KTake Cast 投屏，支持从旧版直接覆盖升级 | `b0d755494425ca4066b828f9f2769cdfbd578d020b411de4e9c3e53bce03d204` |
| **Android TV** | [`KTake-1.1.2-Android-TV.apk`](https://github.com/rifflelin/ktake/releases/download/v1.1.2/KTake-1.1.2-Android-TV.apk) | `1.4 MB` | **Android TV 8.0+ (`arm64-v8a / armeabi-v7a`)**，R8 极简纯流式 KTake Cast 客厅大屏接收端 + 原生 C++ AAudio 低延迟无线麦扩音（零专业 DSP 体积膨胀） | `3eeaebae7f0918049c6c888d5fd1891658117ce8f5bad47a4ad219921e3afa32` |
| **iOS** | [`KTake-1.1.2-iOS-unsigned.ipa`](https://github.com/rifflelin/ktake/releases/download/v1.1.2/KTake-1.1.2-iOS-unsigned.ipa) | `57.2 MB` | **iOS 16.0+**，ARM64 未签名 IPA，内置原生低延迟专业调音机架、8 处稳定性加固与多音轨 KTV MV 支持，推荐在 AltStore / SideStore App 内复制订阅官方源 `https://ktake-update.rosewoodrin.com/altstore-source.json`，或 Sideloadly / 巨魔 / Xcode 自签安装 | `bd6ef0e14677d47492e4596309d291ac3f33fbb06bc49ab998bd8cbc8c988bb9` |

---

## 🆕 v1.1.3 (Windows) / v1.1.2 / v1.1.1 / v1.1.0 重磅更新（查看完整 [CHANGELOG.md](CHANGELOG.md)）

- **🥽 v1.1.3 (Windows 专项) PCVR 零配置独立窗口/一键切独显/OpenXR 预检、4 处 WebXR 防卡加固 & 永久修复端内轻量热更**：PCVR 升级为独立隔离 VR 专属窗口、自动识别核显并提供免管理员「一键切换独显并重开 VR」、自动预检 SteamVR/PICO Connect 与第三方 OpenXR 冲突层并加固 4 处 WebXR 首帧防卡「等待中...」；永久修复 Windows 端内轻量热更解包报错并外置 VRM 伴唱模型，升至本完整包后未来 Windows 小版本将畅通走约 **1.4 MB** 极速热更（macOS / iOS / Android / Android TV 维持 `v1.1.2` 无需更新）。
- **🛠️ v1.1.2 Android 长录音回听/混音闪退根治、iOS 8 处同类加固 & 四端独立版本检测**：Android 切换为 64 KB 分块紧凑 PCM16 存储 + 音高缓存懒加载 + 进入回听及低内存时异步安全释放闲置本地 AI 会话，5 分钟以上超长录音内存峰值大幅骤降、稳态零崩溃；补齐草稿串行保存与重复录音 ID 自愈（优先保留正式录唱）、蓝牙断连与重录权限容错；iOS 同步完成 8 处同类稳定性加固（含回听释放闲置模型、波形后台计算、路由热插拔与来电打断恢复及滑块防崩保护）；四端升级「按平台独立版本检测」，未来单端发补丁时其余平台不再弹出多余提示，Windows `v1.1.0 / v1.1.1` 用户直接走端内 `KTP1` 热更秒升。
- **🌍 v1.1.1 全四端 MVSEP 德国直连节点（`de.mvsep.com`）+ `de → de2` 自动回退与四档节点切换**：macOS、Windows、iOS、Android 默认切至德国直连节点解决国内无代理被分流到新加坡节点导致下载失败的问题；创建任务/查余额遇网络或 `5xx` 故障自动回退 `de2.mvsep.com`（业务/额度错误绝不重复扣费）；四端设置页新增「MVSEP 服务节点」四档切换（德国 / 德国 2 / 自动分流 / 新加坡）且外链同步跟随；macOS / iOS / Android 补齐 3 次下载自动重试，Android 补齐轮询瞬时断网容错。

- **全四端统一 Studio-One 级「专业调音机架（Pro Mode）」& 桌面端原生 AU / VST3 宿主机**：**macOS、Windows、iOS、Android 全四端**共享同一套 C++17 棚级 DSP 核心（`ThirdParty/ktake-pro-dsp/`，实时耳返、录音回听与离线导出 1:1 统一听感），提供 8 大可拖拽排序效果模块（AI 实时谱降噪 + 噪声门、全新稳定版 `LiveAutoTuner V2` 实时修音、6 段动态均衡 + 64 段 FFT 频谱、去齿音、1176 FET + LA-2A 双级压缩、电子管/磁带/控台饱和激励、BPM 乒乓延迟、8 通道 FDN 混响 + 自定义 `.wav` IR 卷积混响）+ True-Peak 限幅/LUFS/伴奏侧链闪避；移动端核心 6 大模块 `+0 ms` 额外干声算法延迟并实时展示顶栏延迟徽标（Android 跑在纯 C++ AAudio 实时回调零 JNI 开销）；桌面端额外原生挂载 4 槽 **AUv2/AUv3（macOS）** 或 **64 位 VST3（Windows）**；全四端内置 8 套棚级预设、**5 秒智能声线匹配**、**四端 `.ktpreset` 双向互通**与自动修音混音后的 **「专业参数精调」**。
- **全四端三大创作升级**：支持曲库 **外挂外部视频彻底消音混搭新 MV**（循环/尾帧、原位替换/另存新曲）；支持「我的录音」**导入外部音频**（纯人声干声可配伴奏全套修音混音，已混音成品原声场直出配歌词/MV 分享）；新增全局非破坏性 **中文歌词一键繁简切换**（`原文 / 简体 / 繁体`，全出口同步并自动保护日文汉字）。
- **Windows PCVR 5 套豪华包厢 + 7 角色 VRM 陪唱 + OBS 透明挂件 + VRChat 联机世界**：5 套 0 ms 秒切豪华包厢、7 角色选人画廊（6 位 CC0 VRM + 3D 花小梨，配 20 段光学动捕与「群魔乱舞」）、全品牌头显与裸手手势适配；OBS 4 款固定地址真透明浏览器源挂件 + ASIO 副路直出；VRChat 单路合流推流/虚拟麦双模式与 12.66 MB 5 包厢世界工程。
- **社区高频痛点治理与全端稳健度升级**：修复 Windows 双显卡笔记本 AI 分离误绑核显卡顿（自动优先 DXGI 高性能独显）；强化 Windows 麦克风实时降噪、前级增益与底噪告警；Android 升级 R8 Release 瘦身包并重构 O(1) 流式导出根治长曲 OOM、修复浅色主题白底白字与 WebDAV `PROPFIND` 报错、回听页常驻伴奏底轨配对；macOS 根治 10 项主线程卡顿。

---

## 🌟 核心亮点全景

### 1. ⚡ 点歌即唱，不用再等，不用再懂模型
- **智能自动选模 · 边播边提自适应预缓冲**：点按 **「伴奏」** 即刻开唱，系统按设备实测算力自动选用最高流畅音质档位；高性能设备秒开伴唱，算力较弱设备自动预缓冲至安全水位，拖动进度条或点选任意歌词句自动优先抢算，后台算完永久本地缓存（自适应分轨压缩存储最高减重 ~90%）。
- **桌面端一次提取双轨 0 ms 秒切（带和声 ↔ 纯伴奏）**：一次推理同时产出并缓存两套分轨，两版本间瞬时切换无需重算；全四端统一 **`0%–100%` 原唱导唱无级滑块**，全程兼容 `±6` 半音无损升降调与 MV 同步。
- **多格式 KTV MV 原伴唱直通**：自动识别双音轨与左右声道原伴唱 MV，免 AI 提取秒开「MV 自带伴奏」并提供极简「互换原伴唱」入口；同时保留可选 **MVSEP 云端分离**（自填个人 Token 即可）。

### 2. 🎛️ 新手一键开唱，全四端进阶棚级调音机架（macOS / Windows / iOS / Android）
- **简单模式 / 专业模式全四端自由切换**：日常练唱开简单模式零负担（6 套标准预设 + 独立「人声音效」真旁路开关，完美兼容外置声卡）；翻唱精录与主播开播一键切入 **专业模式**——**手机与电脑同源 8 模块自由调序 + `LiveAutoTuner V2` 实时修音 + 5 秒智能声线匹配 + 四端 `.ktpreset` 预设双向互通**；桌面端更可挂载 4 槽原生 AU / VST3 外挂插件，彻底省去复杂外部机架软件。
- **全端原生超低延迟耳返**：Windows 自动最优调度原生 C++ **ASIO（~6 ms 往返）** 或低延迟 **WASAPI**，macOS / iOS 走原生 `AVAudioEngine`，Android 走纯 C++ 全双工 `AAudio`（专业机架核心 6 模块 `+0 ms` 附加延迟）。

### 3. 🎬 看到什么唱什么 · 屏幕实时捕获 × 混搭 MV × 短视频直出
- **屏幕实时捕获 AI 消音（macOS / Windows）**：捕获浏览器或任意桌面播放器画面直投主舞台实时消音伴唱（macOS 原生单应用静音，Windows 内置隐形浏览器免驱捕获与 VB-Cable 3 步向导），按需开录同步音画。
- **外挂视频混搭 MV + 外部录音导入 + 离线自动修音混音 v2**：任意视频一键消音合成新 MV；DAW 干声或成品翻唱直接导进回听与出片；离线自动修音支持持久化、**不暂停单点取消/恢复任意修音点位**与 A–B 片段补录自动对齐；支持 **720p / 1080p（9:16 / 1:1 / 16:9 / 原视频画面）MP4、M4A、WAV** 及 macOS **GarageBand `.band` 工程** 导出。

### 4. 🥽 VR 包厢、OBS 直播与客厅 KTV 全场景延伸
- **Windows PCVR & VRChat**：5 套豪华包厢 0 ms 切换、7 位二次元 VRM / 花小梨陪唱互动、全品牌头显与桌面 3D 预览，还可一键推流进 VRChat 联机包厢。
- **OBS 唱歌直播挂件**：4 款真透明挂件固定地址免重配，歌手耳机保持超低延迟 ASIO 监听，直播间声音与透明歌词同步直出。
- **Android TV 客厅 KTV（KTake Cast）**：`1.4 MB` 轻量电视端配合 Android 手机一键投屏大歌词/MV + 手机无线麦扩音。

### 5. 📂 曲库完全归你，本地 + 网盘 + 四端通用插件自由扩展
- **本地零拷贝实时监听 & 全能歌词系统**：桌面端绑定文件夹零拷贝直连，支持批量拖拽/移动端系统分享入库、拼音首字母检索；在线歌词优先逐字时间轴，支持双语上下双行、**中文歌词一键繁简切换**、日语自动罗马音注音与多版本改词工坊。
- **个人云盘原生直连**：全四端支持 **百度网盘（内置网页一键登录）**、**WebDAV（NAS / Alist / OpenList 挂载夸克与 115 等）** 与 **Subsonic / Navidrome**。
- **100% 纯净中立核心 + 四端通用插件中心**：零预装第三方内容源；四端统一支持纯前端 **`js_web` 通用插件包（`.zip`）**，第三方开发者可前往 **[KTake Plugin SDK](https://github.com/rifflelin/ktake-plugin-sdk)** 独立开发调试；内置三套视觉主题、简/繁/英三语界面与 **Ed25519 签名端内更新**。

---

## 四端（含 Android TV）能力全景对比

| 功能模块 | macOS（SwiftUI） | Windows（Electron） | iOS（SwiftUI） | Android / TV（Kotlin + Compose） |
| --- | :---: | :---: | :---: | :---: |
| **智能离线伴奏提取（边播边提）** | ✅ 双轨旗舰 + 双档极速 | ✅ 独显优先双轨旗舰 + 双档极速 | ✅ 带和声 / 纯伴奏 / 极速 | ✅ 带和声 / 纯伴奏 / 极速 |
| **全模式统一导唱滑块（0%–100%）** | ✅ 0 ms 无级调节 | ✅ 0 ms 无级调节 | ✅ 0 ms 无级调节 | ✅ 0 ms 无级调节 |
| **低延迟耳返音频引擎** | ✅ AVAudioEngine | ✅ 原生 C++ WASAPI / ASIO | ✅ AVAudioEngine | ✅ AAudio 全双工 |
| **棚级专业调音机架（8 模块 + `.ktpreset` 互通）** | ✅ 8 模块 + 4 槽 AUv2/AUv3 | ✅ 8 模块 + 4 槽 64 位 VST3 | ✅ 8 模块原生低延迟（核心 `+0 ms`） | ✅ 8 模块纯 C++ AAudio（核心 `+0 ms`） |
| **屏幕实时捕获 × AI 消音伴唱** | ✅ ScreenCaptureKit 单应用静音 | ✅ 进程隔离 / 内置浏览器 / VB-Cable | —（桌面专属） | —（桌面专属） |
| **多格式 KTV MV + 外挂视频混搭 MV** | ✅ 18 格式 + 纯 Swift 封装 | ✅ 18 格式 + FFmpeg | ✅ 纯 Swift MKV/FLV + 混搭 | ✅ 多格式 + 混搭 |
| **导入外部录音（干声 / 成品）** | ✅ | ✅ | ✅ | ✅ |
| **中文歌词繁简切换 + 日语罗马音** | ✅ 全出口同步（保护日文） | ✅ 全出口同步（保护日文） | ✅ 全出口同步（保护日文） | ✅ 含 TV 投屏同步 |
| **本地监听 + 百度网盘 / WebDAV / Subsonic** | ✅ 零拷贝监听 + 直连 | ✅ 零拷贝监听 + 直连 | ✅ 系统分享 + 直连 | ✅ 系统分享 + 直连 |
| **插件管理中心（四端通用 `.zip`）** | ✅ `js_web` / HTTP / CLI / Web | ✅ `js_web` / HTTP / CLI / Web | ✅ `js_web` / HTTP + 分享安装 | ✅ `js_web` / HTTP + 分享安装 |
| **自动修音混音 v2 + 单点开关 + A–B 补录** | ✅ | ✅ | ✅ | ✅ |
| **实时预览导出 MP4 / M4A / WAV** | ✅ AVAssetWriter + GarageBand | ✅ Canvas + FFmpeg | ✅ AVAssetWriter | ✅ O(1) 流式 MediaCodec |
| **PCVR 5 套包厢 / OBS 挂件 / VRChat** | — | ✅ 全套内置 | — | — |
| **KTake Cast 客厅电视投屏 & 无线麦** | — | — | — | ✅ 手机投屏 + 1.4 MB TV 接收端 |
| **三套主题 + 简繁英三语 + 签名端内更新** | ✅ | ✅ 含 `KTP1` 热更 | ✅ 含 AltStore 源 | ✅ |

---

## 5 步快速上手

1. **接入曲库或直接开唱**：拖入/分享本地音视频与 `.lrc` 歌词、绑定文件夹或百度网盘/Alist WebDAV、按需装第三方插件，或在桌面端打开 **「屏幕实时捕获」** 看到什么唱什么。
2. **一键开伴奏与导唱调节**：点击 **「伴奏」** 自动选模边播边提；滑动底部滑块在 `0% 纯伴奏` ↔ `100% 原唱` 间无级调节。
3. **调音域与选调音模式**：用 `±6` 半音无损升降调、繁简/罗马音歌词与音准轨道练唱；四端进阶玩家均可切入 **「专业模式」** 体验 5 秒智能声线、实时修音与 `.ktpreset` 跨端预设（桌面端额外支持 AU/VST3 插件）。
4. **戴耳机录唱**：启用麦克风与低延迟返听，或通过 OBS 挂件/PCVR 包厢直接开唱直播，始终保留纯净干声。
5. **修音、混搭与出片**：在「我的录音」中一键自动修音混音、点「专业参数精调」微调或做 A–B 补录，也可导入外部干声或给歌外挂视频混搭 MV，预览无误后导出 **720p / 1080p 短视频 MP4、M4A/WAV** 或（macOS）**GarageBand `.band` 工程**。

---

## 插件开发与参考源码

- **第三方插件开发**：无需获取 KTake 源码，直接访问 **[KTake Plugin SDK](https://github.com/rifflelin/ktake-plugin-sdk)**（MIT）获取 TypeScript 类型定义、本地调试器、一键打包工具与四端通用 `js_web` 模板。
- **macOS 参考源码**：本公开仓库包含 macOS 端 SwiftUI 与音频 DSP 参考源码（`Sources/`）、跨平台 C++17 棚级 DSP 核心（`ThirdParty/ktake-pro-dsp/`）及 Signalsmith Stretch 依赖（`ThirdParty/signalsmith-stretch/`）；五端完整预编译安装包（含离线模型权重与打包模板）均通过 **[GitHub Releases](https://github.com/rifflelin/ktake/releases)** 官方发布。

---

## ☕ 支持作者

KTake 目前完全免费开放给个人使用，无云端订阅限制。如果这个工具帮你省下了找伴奏、调机架和剪辑的时间，欢迎给仓库点个 **Star ⭐**，也可以通过爱发电或 Ko-fi 自愿请作者喝杯咖啡，支持五端持续维护：

- **爱发电赞赏（国内 · 微信 / 支付宝）**：**[https://afdian.com/a/rifflelin](https://afdian.com/a/rifflelin)**
- **Ko-fi 赞赏（海外 · PayPal / 信用卡）**：**[https://ko-fi.com/rifflelin](https://ko-fi.com/rifflelin)**

> **说明**：爱发电与 Ko-fi 仅为纯自愿赞赏，不对应任何软件授权、付费解锁功能或商业服务承诺；软件全部功能对所有个人用户一致免费开放。

---

## 离线隐私、免责、商标与许可说明

- **本地离线优先与隐私**：默认内置的伴奏分离、专业机架 DSP、升降调、耳返、修音混音与音视频导出均在用户设备本机离线完成，软件不设官方云端服务器，也不会主动上传你的录音干声或个人曲库。联网仅用于检查版本更新、公开歌词/元数据辅助查询，以及用户主动配置并触发的第三方服务（如自填个人 API Token 使用 **MVSEP 云端分离**、个人网盘或第三方插件）。
- **纯工具免责声明**：KTake 仅为本地录唱与音频处理工具，软件本身及官方仓库不内置、不提供任何受版权保护的音乐或视频资源下载，请用户自行确保所导入素材具有合法使用权。
- **商标声明**：`VST is a registered trademark of Steinberg Media Technologies GmbH, registered in Europe and other countries.`
- **作者与官方渠道**：**木木花梨（rifflelin）** · [GitHub 主页](https://github.com/rifflelin/ktake) · [Bilibili · 木木花梨](https://space.bilibili.com/346356193) · **官方分享交流 QQ 群：`1136427419`** · [爱发电](https://afdian.com/a/rifflelin) · [Ko-fi](https://ko-fi.com/rifflelin)。KTake 官方安装包仅通过作者 GitHub Releases 与 B 站主页发布指引，软件内自动更新走内置签名通道（`ktake-update.rosewoodrin.com`），不提供独立网页下载入口；请勿在非官方渠道购买第三方换皮或二次打包版本。
- **[LICENSE](LICENSE)** — **保留所有权利（All Rights Reserved · Source-Available）**。`Copyright © 2026 木木花梨 (rifflelin). All Rights Reserved.` 本仓库源码与 Releases 安装包仅限个人非商业学习、自编译与使用；**未经作者书面授权，严禁任何形式的商业使用，以及收费或免费的二次分发/打包搬运**。商业授权合作请联系 `@rifflelin`。
- **[ThirdPartyNotices.txt](scripts/distribution/ThirdPartyNotices.txt)** — 全平台第三方开源组件与许可声明（含 MIT / Apache-2.0 / BSD / PSF / LGPL v2.1+ 及 Steinberg VST 3 声明）。
- **Windows 内置 FFmpeg（LGPL v2.1+）对应源码下载**：Windows 安装包以独立外部子进程方式调用未经修改的 LGPL v2.1+ 版 `ffmpeg.exe`（`FFmpeg N-129333-g7fdb4c2341` / `autobuild-2026-11-27-12-42`），对应精确源码与构建配方可直接下载：[FFmpeg 源码 `7fdb4c2341` (tar.gz)](https://codeload.github.com/FFmpeg/FFmpeg/tar.gz/7fdb4c2341)（[GitHub Commit](https://github.com/FFmpeg/FFmpeg/tree/7fdb4c2341)） · [FFmpeg-Builds 构建脚本 `autobuild-2026-11-27-12-42`](https://github.com/FFmpeg-Builds/FFmpeg-Builds/releases/tag/autobuild-2026-11-27-12-42)（[tar.gz](https://codeload.github.com/FFmpeg-Builds/FFmpeg-Builds/tar.gz/refs/tags/autobuild-2026-11-27-12-42)）；如上游链接失效，自发布日起 3 年内均可通过 [GitHub Issues](https://github.com/rifflelin/ktake/issues) 索取归档源码包。
