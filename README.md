# KTake · 跨平台离线 AI 录唱与短视频创作工作台

<p align="center">
  <strong>全端本地 AI 伴奏分离 · 专业级无损升降调 · 一键修音混音 · 三态对嘴型互动舞台 · 短视频直出分享</strong>
</p>

<p align="center">
  <img alt="Version" src="https://img.shields.io/badge/version-0.12.0-blue" />
  <img alt="License" src="https://img.shields.io/badge/license-All%20Rights%20Reserved-red" />
  <img alt="macOS" src="https://img.shields.io/badge/macOS-14%2B-000000?logo=apple" />
  <img alt="iOS" src="https://img.shields.io/badge/iOS-16%2B-007AFF?logo=apple" />
  <img alt="Android" src="https://img.shields.io/badge/Android-8.0%2B%20(API%2026)-3DDC84?logo=android&logoColor=white" />
  <img alt="Windows" src="https://img.shields.io/badge/Windows-10%2F11%20x64-0078D6?logo=windows" />
</p>

**KTake** 是一款面向翻唱爱好者、居家练唱与短视频音乐创作者的跨平台本地录唱工作台，覆盖 **macOS、iOS、Android、Windows** 四大平台。所有核心音频处理——包括 **AI 伴奏提取、高质量升降调、低延迟效果耳返、自动修音混音、实时音准打分与对嘴型短视频渲染**——均在设备本机离线完成，无需上传云端、无订阅限制。

> **仓库说明**：本公开仓库仅保留 **macOS 端参考源码（v0.12.0）**；**iOS / Android / Windows** 客户端及各平台完整预编译安装包请直接前往 **[GitHub Releases](https://github.com/rifflelin/ktake/releases)** 下载。本仓库采用 **保留所有权利（All Rights Reserved）** 许可，仅限个人非商业学习与自编译，严禁商用及任何形式的二次分发，详见 [LICENSE](LICENSE)。

---

## 核心特色功能

### 1. 端侧离线 AI 伴奏提取（NPU / ANE 硬件加速）
- **移动端双模式离线提取（iOS & Android）**：两套模型均直接内置于安装包，零云端依赖，打开即用：
  - **高质量提取（推荐）**：基于 **Mini-BS-RoFormer V2.5**，人声去除极致干净且高频乐器尾音保留通透。iOS 走 **CoreML + Apple Neural Engine**（3.5 分钟歌曲实测 ~8.5–9.5 秒），Android 支持高通 **QNN Hexagon HTP NPU** 硬件加速并自动兼容多线程 CPU 回退。
  - **快速提取**：基于 **UVR-MDX-NET-Inst_HQ_4**，兼顾纯伴奏干净度与极速出片（Apple Silicon ~2.5 秒，高通 NPU ~4–5 秒）。
- **桌面端三模式全离线内置分离（macOS & Windows）**：全部 3 套 SOTA RoFormer 模型均已直接内置于安装包，**零下载、零外部依赖、开箱离线可用**（macOS 走 Apple 原生 **CoreML Metal GPU**，Windows 走 **ONNX Runtime DirectML GPU 加速**并自动回退 CPU）：
  - **高品质带和声（默认推荐）**：基于 **Mel-Band RoFormer Karaoke Aufr33 ViperX**，旗舰级消除主唱、完整保留背景和声与乐器细节。
  - **高品质不带和声**：基于 **BS-RoFormer Inst Resurrection (Unwa)**，旗舰级纯器乐提取，人声与和声去除彻底。
  - **极速提取**：基于 **Mini-BS-RoFormer V2.5**，十余秒极速出片，兼顾高干净度与响应速度。
- **可选 MVSEP 云端伴奏分离（全四端通用 · 透明限额感知）**：除本机全离线模型外，全四端均将 **MVSEP（`mvsep.com/api`）** 接入为一级自选引擎（在「设置」或提取面板填入自己的 API Token 即可使用），提供 **MVSEP 云端纯伴奏** 与 **MVSEP 云端留和声**，内置今日已用计数、一键查询剩余点数与限额中文提示。
- **双轨同步与无缝切换**：每次提取自动产出时间精确对齐的 **伴奏轨（`instrumental.wav`）+ 参考人声轨（`.vocals.wav`）**；舞台顶部一键在「原唱 / 伴奏」间无缝切换，自动保持当前播放进度、同步歌词、MV、升降调与 A/B 循环状态。

### 2. 专业级高保真升降调（Signalsmith Stretch 1.3.2）
- 全四端统一集成开源专业音高/变速引擎 **Signalsmith Stretch 1.3.2**（MIT），支持 **−6 到 +6 半音**自由调音且播放速度不变。
- 彻底解决传统 FFT/WSOLA 升降幅度大时容易跑调、金属伪影与处理缓慢的问题，切调响应极快、乐器泛音与人声质感自然。

### 3. 低延迟实时耳返与广播级人声效果链
- 四端均提供「低延迟监听模式」，在压低延迟的同时**完整保留实时效果链**：低切、4 段参量均衡（厚度/明亮度/空气感）、零前瞻噪声门、光耦压缩器、房间/板式/大厅混响与节拍回声。
- **Android 端**搭载纯回调驱动的 **AAudio 全双工引擎**，支持有线耳机与 USB-C 声卡直连；移动端自动检测耳机连接，防止外放啸叫。
- 原始录音始终保存纯净干声 WAV，伴奏与监听效果不会串录进去，便于后期反复调音或重混。

### 4. 一键自动修音、母带混音与 A–B 精准补录
- **全离线无爆音 AutoPitchMix 管线**：高精度基频追踪 + 连续音岛分组 + Signalsmith Stretch 共振峰保持连续音高修正 + 相关度自适应平滑拼接，衔接光耦压缩、空气感 EQ / 轻饱和 / 去齿音，并自动对照原唱参考人声完成响度对齐与动态乐句跟随。
- **修音点位可视化复核 & 实时单点取消/恢复**：自动标出全部生效的修音与疑似错音点位，支持跳转试听与**不暂停播放、毫秒级实时单独取消或恢复任意一处修音**，并自动同步到 WAV 与短视频分享导出。
- **非破坏性 A–B 补录（Punch-in）**：对不满意的乐句设定 A、B 点即可精准补录，支持原版与补录版本 A/B 对比择优，原始录音永久保留。

### 5. 三态互动舞台、实时音准打分与弹唱跟弹
- **三种实时互动舞台视觉**：
  1. **流光舞台**：音频驱动动态流光球、谐波丝带与 20 段对称频谱条 + 同步扫光歌词。
  2. **花小梨对嘴型**：实时共振峰分析（A/O/E 口型）与能量驱动角色张嘴合唱、眨眼、摇摆与漂浮音符。
  3. **照片开口**：导入任意个人/宠物照片并拖拽定位嘴部区域，立刻变身对嘴型合唱主角。
- **实时音准轨道与逐句评分（Singing Score）**：基于参考人声构建 Pitch Guide 音准线，实时绘制演唱音高轨迹并输出逐句命中反馈与总分。
- **弹唱和弦跟弹（macOS）**：自动分析歌曲和弦走向，支持键盘触发钢琴/吉他伴奏声部跟弹练唱。

### 6. 多版本非破坏性改词工坊（Lyricist Studio）
- 支持**「编辑原词」**与**「音节点位填词」**两种填词模式（内置日语汉字假名读音词典辅助），可为同一首歌曲保存多套自定义翻唱/二创歌词版本，随时切换且绝不覆盖原歌词。

### 7. 内置搜歌、同步歌词与高效管理
- 集成 **LRCLIB** 自动匹配同步 LRC 歌词（支持逐句与逐字时间戳扫光、歌词偏移微调），支持「我的录音」批量多选删除与「舞台歌词字号缩放（75%–150%）」个性化设置。

### 8. 短视频直出分享 & GarageBand 专业工程导出
- **跨端短视频 / 音频分享导出（四端通用）**：支持整首或自定义精彩片段（一键带入 A–B 点 / 前 30 秒 / 高潮 30 秒 / 60 秒）导出为 **MP4 短视频（9:16 竖屏 / 1:1 方形 / 16:9 横屏，统一内置 KTake 水印）**、**M4A 分享音频** 或 **无损 WAV**，支持直接保存相册并分享至抖音、微信、小红书、B 站。
- **GarageBand 专业多轨导出（macOS 专属）**：支持将伴奏与多条同调人声导出为起点对齐的分轨 WAV，或直接打包为开箱可编辑的 `.band` GarageBand 工程文件。

---

## 四端能力全景对比

| 功能模块 | macOS（原生 SwiftUI） | iOS（原生 SwiftUI） | Android（Kotlin + Compose） | Windows（Electron） |
| --- | :---: | :---: | :---: | :---: |
| **本地导入 / 拖拽曲库 & 同步歌词** | ✅（含 MV 画面同步） | ✅ | ✅ | ✅（含 MV 画面同步） |
| **离线 AI 伴奏提取** | ✅ 三模式（CoreML GPU 全内置） | ✅ 双模式（CoreML ANE） | ✅ 双模式（QNN HTP / CPU） | ✅ 三模式（DirectML GPU / CPU） |
| **可选 MVSEP 云端分离** | ✅ 纯伴奏 + 留和声 | ✅ 纯伴奏 + 留和声 | ✅ 纯伴奏 + 留和声 | ✅ 纯伴奏 + 留和声 |
| **高质量无损升降调（±6 半音）** | ✅ Signalsmith Stretch | ✅ Signalsmith Stretch | ✅ Signalsmith Stretch | ✅ Signalsmith Stretch |
| **低延迟实时耳返与完整人声效果链** | ✅ AVAudioEngine | ✅ AVAudioEngine | ✅ AAudio 全双工 | ✅ AudioWorklet |
| **一键无爆音修音与混音 + 单点实时取消** | ✅ | ✅ | ✅ | ✅ |
| **A–B 循环练唱 & 非破坏性片段补录** | ✅ | ✅ | ✅ | ✅ |
| **三态舞台视觉（流光 / 花小梨 / 照片开口）** | ✅ | ✅ | ✅ | ✅ |
| **实时音准打分（Pitch Guide & Score）** | ✅ | ✅ | ✅ | ✅ |
| **多版本改词工坊（Lyricist Studio）** | ✅ | ✅ | ✅ | ✅ |
| **录音批量多选删除 & 歌词字号缩放设置** | ✅（75%–150%） | ✅（75%–150%） | ✅（75%–150%） | ✅（75%–150%） |
| **短视频 MP4 / M4A / WAV 片段分享导出** | ✅ AVAssetWriter | ✅ AVAssetWriter | ✅ MediaCodec + MediaMuxer | ✅ Canvas + FFmpeg |
| **GarageBand `.band` / PlayAlong 跟弹** | ✅ | —（专注移动体验） | —（专注移动体验） | — |

---

## 各平台下载与安装说明

前往 **[GitHub Releases（最新版本）](https://github.com/rifflelin/ktake/releases/latest)** 下载对应平台完整安装包：

- **macOS**：`KTake-*-macOS-universal.dmg`（支持 **macOS 14+**，Apple 芯片 / Intel 通用包，内置三套 CoreML 模型与 GarageBand 工程模板）；如首次打开提示未公证，请参照 [Apple 打开说明](https://support.apple.com/zh-cn/102445)。
- **Windows**：`KTake-*-Windows-x64.exe`（支持 **Windows 10/11 x64** 自解压包，双击自解压后运行 `KTake.exe`，内置 DirectML GPU 引擎与全部三套 ONNX 模型）。
- **Android**：`KTake-*-Android.apk`（支持 **Android 8.0+ / API 26，arm64-v8a**，内置高质量/快速双离线模型，高通骁龙平台自动启用 Hexagon HTP NPU 硬件加速）。
- **iOS**：`KTake-*-iOS-unsigned.ipa`（支持 **iOS 16.0+**，Release 优化构建未签名 IPA，内置 ANE 双离线模型，可通过自签工具或 Xcode 安装）。

---

## macOS 源码说明

本公开仓库保留 **macOS 端（v0.12.0）** 的核心 SwiftUI 与音频 DSP 参考源码（`Sources/`）及 Signalsmith Stretch 依赖（`ThirdParty/signalsmith-stretch/`）。

- 编译参考脚本位于 `scripts/build-app.sh`（需 Xcode Command Line Tools，完整安装包所需的预编译 CoreML 模型与打包模板请从官方 Releases 获取）。
- **数据存储与外置硬盘（macOS）**：点击顶部工具栏 **「设置」**（`⌘,`）可调整舞台歌词字号（75%–150%）与独立数据目录（默认 `~/Library/Application Support/KTV Pro/`），按 `⇧⌘F` 可在 Finder 中直达录音文件夹。

---

## 许可与版权声明

- **[LICENSE](LICENSE)** — **保留所有权利（All Rights Reserved · Source-Available）**。本仓库源码与 Releases 安装包仅限个人非商业学习、自编译与使用；**未经作者书面授权，严禁任何形式的商业使用，以及收费或免费的二次分发/打包搬运**。商业授权合作请联系 `@rifflelin`。
- **[ThirdPartyNotices.txt](scripts/distribution/ThirdPartyNotices.txt)** — 第三方开源组件（Signalsmith Stretch MIT、ONNX Runtime、go-music-dl 等）与模型来源声明。
