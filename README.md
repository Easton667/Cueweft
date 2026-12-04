# Cueweft

[![CI](https://github.com/Easton667/SubLingo/actions/workflows/build.yml/badge.svg)](https://github.com/Easton667/SubLingo/actions/workflows/build.yml)

Cueweft 是 iOS / iPadOS 实时字幕与翻译应用。它通过麦克风或 ReplayKit 接收音频，使用 Apple Speech 和 Translation 在设备端生成字幕与译文，并可通过画中画或灵动岛显示。可选功能包括设备端说话人分组和 AI 会话摘要。项目源码采用 MIT 许可证。

## 功能特性

- 实时字幕：流式语音识别，边说边出字（部分结果实时预览）
- 实时翻译：每句识别完成后自动翻译，原文 + 译文双语显示
- 双音频来源：麦克风直录 / 系统共享音频（广播扩展捕获设备播放的声音）
- 灵动岛 / 锁屏字幕：录制中可随时手动开启（默认不自动开启），按句 + 约每秒一次的部分结果同步
- 画中画字幕：点击画中画按钮把最新字幕送入系统 PiP 窗口（需用户手动触发，系统不允许启动即进入画中画）
- AI 引擎自动选择：首次启动检测设备能力——支持 Apple Intelligence（iOS 26+）则推荐苹果设备端大模型；不可用则引导配置自定义 OpenAI 兼容 API；后期随时在设置中切换
- 会话 AI 摘要 + 译文润色（长按字幕行）
- 设备端识别：语音识别使用 iOS 26 SpeechAnalyzer，全程在本机运行、音频不上传；翻译在设备端完成（需已安装语言包）
- 16 种语言可选，语言对自由组合
- 会话记录：自动保存 JSON，可回看、左滑删除、纯文本分享导出
- iPad 适配：支持分屏 / 台前调度自由调节窗口，宽屏内容居中布局
- 原生体验：SwiftUI + SF Symbols，深色模式、动态字体、VoiceOver，API Key 存系统钥匙串

## 系统要求

| 项目 | 要求 |
|---|---|
| 系统 | iOS 26.0+（AI 功能需设备支持 Apple Intelligence） |
| 开发环境 | macOS + Xcode 26/27（苹果智能路径需 Xcode 26+ 编译） |
| 运行 | 真机（模拟器无麦克风输入，广播扩展也需真机调试） |
| 签名 | 真机签名需要能为新版 App ID 启用 App Groups 的 Apple Developer 团队 |

## 技术架构

```
SubLingo/
├── project.yml                     # XcodeGen：主 App + Widget 扩展 + 广播扩展
├── Broadcast/                      # ReplayKit 广播上传扩展（系统音频捕获）
│   ├── SampleHandler.swift         # 捕获 .audioApp/.audioMic 采样，转 44.1k/16bit/单声道
│   └── Info.plist                  # NSExtensionPointIdentifier = broadcast-services-upload
├── Widget/                         # Live Activity 扩展（灵动岛 / 锁屏 UI）
│   ├── LiveSubtitleWidget.swift
│   └── Info.plist                  # widgetkit-extension
└── Sources/
    ├── App/                        # 入口（依赖注入、首启引导）+ 根 TabView
    ├── Models/                     # LanguageOption / CaptionSegment / TranscriptSession / AudioSourceMode
    ├── Shared/                     # 主 App 与扩展共享
    │   ├── LiveCaptionAttributes.swift   # Live Activity 属性
    │   └── AudioStreamProtocol.swift     # 本地音频流协议（端口 / 格式）
    ├── Services/
    │   ├── SpeechRecognizerService       # Speech 流式识别（麦克风 + 外部音频）
    │   ├── SystemAudioStreamServer       # 接收广播扩展的 localhost TCP 音频 → PCM Buffer
    │   ├── TranslationService            # Translation 框架（SwiftUI translationTask 注入会话）
    │   ├── AIProvider / AppleIntelligenceProvider / OpenAICompatibleProvider / AIService
    │   ├── LiveActivityService            # ActivityKit 灵动岛字幕
    │   ├── TranscriptStore / KeychainStore / SettingsStore
    ├── ViewModels/                 # LiveSessionViewModel 会话编排（双音频源）
    ├── Views/                      # 实时字幕 / 记录 / 设置 / 首启引导 / 广播选择器
    └── Resources/                  # Info.plist（后台音频、Live Activity、多场景）+ Assets
```

系统音频数据流：

```
系统音频（其他 App 播放）
  → ReplayKit Broadcast Upload Extension（SampleHandler）
  → CMSampleBuffer 转 PCM（44.1k / 16bit / mono）
  → localhost TCP（127.0.0.1:51235，长度前缀分包）
  → 主 App SystemAudioStreamServer → AVAudioPCMBuffer
  → SpeechAnalyzer 输入流（AVAudioConverter 转换后喂入，无麦克风引擎）
  → 识别 → 翻译 → 灵动岛 / 锁屏（可选）
```

## 快速开始

### 方式一：XcodeGen（推荐）

```bash
brew install xcodegen            # 如未安装
xcodegen generate                # 生成主 App + 两个扩展 target
open Cueweft.xcodeproj
```

### 方式二：手动创建

1. Xcode → New Project → iOS App（SwiftUI，`Cueweft`，最低 26.0）
2. 将 `Sources` 拖入主 target，将 `Sources/Shared/` 同时加入扩展 target
3. 新建 Widget Extension target（勾选 Live Activities）与 Broadcast Upload Extension target，分别用 `Widget/`、`Broadcast/` 目录
4. 主 target Info.plist 合并 `Sources/Resources/Info.plist` 键（麦克风/语音识别用途、`UIBackgroundModes=audio`、`NSSupportsLiveActivities`、`UIApplicationSceneManifest`、`UIRequiresFullScreen=false`）

### 真机运行

1. Signing & Capabilities 选择 Team（免费账号即可）
2. 首次启动会弹出 AI 引擎选择；随后授权麦克风（首次使用某语言时可能需要下载识别模型）
3. 系统音频模式：点击字幕页下方广播按钮 → 系统弹窗选择「Cueweft 广播」并开始直播，再播放需要字幕的音频；结束时点击 App 内红色停止按钮，在弹出的系统共享控件中结束共享（或从控制中心停止录屏），App 检测到音频流断开后会自动保存记录并收尾

## 二次开发指引

- **替换识别引擎**：实现 `SpeechRecognizing`，包含麦克风和外部音频入口 `startExternalAudio` / `appendExternalBuffer`
- **替换翻译引擎**：实现 `TextTranslating`
- **替换 AI 引擎**：实现 `TextAIProviding`
- **系统音频流协议**：见 `AudioStreamProtocol`，分包为「4 字节大端长度 + PCM(Int16 mono 44.1k)」
- **新增语言**：在 `LanguageOption.all` 追加

## 已知限制（iOS 平台约束）

- iOS 沙盒不允许 App 悬浮在其他应用上显示字幕；系统级方案是 设置 → 辅助功能 → 实时字幕
- 系统共享音频通过 ReplayKit 广播扩展捕获，必须由用户在系统弹窗确认；App 使用静音音频保持后台运行以持续接收广播
- 画中画字幕需用户手动点击进入；灵动岛按句更新，不支持逐字刷新
- 设备端语音识别语言由 SpeechTranscriber 支持列表决定，首次使用需下载模型；翻译要求设备已安装对应语言包
- 苹果智能要求兼容设备并启用 Apple Intelligence。可在设置中选择自定义 AI API，也可以关闭 AI 增强。

## 隐私说明

会话默认保存在设备上，可由用户删除或分享。使用自定义 AI 时，用户可以授权将相关字幕文本发送到自己配置的服务地址。在线词典由用户主动发起查询。详情见 [隐私与数据使用](Sources/Resources/PrivacyAndServices.txt)。

## CI

GitHub Actions 默认使用 Release 配置构建无诊断版 `Cueweft-unsigned.ipa`，并检查包内标识、许可和隐私文件。手动运行 CI 并勾选 `diagnostics` 可构建带调试工具的版本。

## 签名与旧版数据

| 项目 | 旧版 | Cueweft |
|---|---|---|
| 主 App | `com.example.sublingo` | `com.example.cueweft` |
| ReplayKit 广播 | `com.example.sublingo.broadcast` | `com.example.cueweft.broadcast` |
| Widget | `com.example.sublingo.widget` | `com.example.cueweft.widget` |
| App Group | 无 | `group.com.example.cueweft`，用于主 App 和广播扩展的共享容器授权 |
| 主 App 的默认钥匙串组 | `<AppIdentifierPrefix>.com.example.sublingo` | `<AppIdentifierPrefix>.com.example.cueweft` |
| API Key 服务名 | `LiveSubtitleTranslator.ai` | `com.example.cueweft.ai` |

在 Apple Developer 后台注册三个新版显式 App ID 以及新版 App Group，为主 App 和广播扩展勾选同一个组，并重新生成对应的 provisioning profiles。项目沿用原开发团队设置方式。字幕音频仍通过本机 TCP 传输，新版使用不同的端口，旧版与新版可以分别保留。新版使用独立的数据容器，旧字幕、设置、模型缓存与 API Key 留在旧版中，API Key 需要在新版重新填写。

## 说话人分组

设备端分组使用 FluidAudio 0.18.5 的流式 Diarizer。按声音把同一会话中的片段归到「说话人 1」「说话人 2」等。可选的姓名推断来自字幕里的自我介绍和称呼，结果只是文本推断，不用于验证真人身份。分段和声纹嵌入模型由 Fluid Inference 转换为 Core ML，首次启用时下载。详细来源与许可见 [第三方声明](Sources/Resources/OpenSourceNotices.txt)。

构建制品用于开发验证。面向用户的分发须通过适用的 Apple 授权渠道。

## 参考

- [Apple: SpeechAnalyzer / SpeechTranscriber（iOS 26）](https://developer.apple.com/documentation/speech/speechanalyzer)
- [Apple: Recognizing Speech in Live Audio（SpokenWord 示例）](https://developer.apple.com/cn/documentation/speech/recognizing-speech-in-live-audio)
- [Apple: TranslationSession](https://developer.apple.com/documentation/translation/translationsession)
- [Apple: Foundation Models](https://developer.apple.com/documentation/foundationmodels)
- [Apple: ReplayKit](https://developer.apple.com/documentation/replaykit)
- [Apple: ActivityKit / Live Activity](https://developer.apple.com/documentation/activitykit)
- [WhisperBoard（GPL-3.0 转写参考）](https://github.com/Saik0s/Whisperboard)
- [sherpa-onnx（Apache-2.0 本地识别引擎）](https://github.com/k2-fsa/sherpa-onnx)
- [WhisperKit（MIT 实时转写框架）](https://github.com/argmaxinc/WhisperKit)

## 协议

项目源码采用 [MIT 许可证](LICENSE)。编译包随附 [开源许可证与第三方声明](Sources/Resources/OpenSourceNotices.txt)，App 内可在「设置 → 许可与隐私」查看。

二次分发时应保留项目版权和许可证，并按实际包含的组件、模型与素材保留各自的许可与署名。第三方服务由其条款约束。公开发布前应确认目标地区的产品名称与标志使用权，并核对 [Apple 分发条款](https://developer.apple.com/support/terms/)。
