# ParakeetProvider — 设备端语音转文字

English: [parakeet-provider.md](parakeet-provider.md)

`ParakeetProvider` 是 WhisperKey 的本地语音转文字包目标：通过
[FluidAudio](https://github.com/FluidInference/FluidAudio) 0.12.0 在设备端运行
Parakeet TDT 0.6B（Core ML，Apple Silicon，macOS 14+）。它已作为第三个转写提供方
**"Parakeet (on-device)"** 接入应用 —— 见[应用接入](#应用接入)。设备端意味着：
无需 API 密钥、零费用、转写时零网络。音频绝不离开这台 Mac；唯一的例外是
[模型下载：外联与缓存](#模型下载外联与缓存)中记载的一次性模型下载。

## 契约

该目标只实现既有的转写协议，别无其他：

```swift
public protocol TranscriptionProvider: Sendable {
    func transcribe(audio: EncodedAudio, language: String?) async throws -> String
}
```

- `ParakeetModel` —— `.ultra`、`.v3`，默认 `.ultra`；`String` 原始值便于持久化。
  见[模型变体](#模型变体与语言)。
- `ParakeetProvider(model:)` —— 真实引擎。
- `ParakeetProvider(transcribeWAV:)` —— 测试接缝。两个初始化器安装的都是
  `@Sendable (Data) async throws -> String` 闭包；生产路径在接缝之下运行的代码
  与注入的伪实现在接缝之上看到的完全一致：字节原样进入，去除首尾空白的文本输出。
- `language:` 参数**被忽略**。模型在每次转写时自动检测其 25 种语言之一；
  引擎没有按调用指定语言的参数。保留该参数仅为符合 `TranscriptionProvider`。
- 空音频（`EncodedAudio.data` 为零字节）立即以
  `clientError(status: 400, …)` 失败，不调用引擎。空转写结果是合法结果，返回 `""`。
- Sendable：`ParakeetProvider` 是由 `@Sendable` 闭包构成的结构体；引擎置于 actor 中。

## 应用接入

第三个转写提供方的应用级契约：

- **名称**："Parakeet (on-device)"，即 `SettingsStore` 中的
  `TranscriptionProviderID.parakeetLocal`（原始值 `parakeetLocal`）。
- **无需 API 密钥**：`parakeetLocal.usesAPIKey` 为 `false`，设置面板完全隐藏
  "API Key" 一行 —— 没有可输入的字段。`apiKey(for:)` 返回 `""`，
  `setAPIKey(_:for:)` 与 `deleteAPIKey(for:)` 均为空操作：该提供方
  **绝不写入、读取或删除任何 Keychain 条目**。
- **密钥校验**：本地分支的 `TranscriptionProviderID.validateAPIKey(_:)` 立即返回
  `.unavailable(message: "Parakeet (on-device) needs no API key.")`。没有需要校验的
  东西，也不触碰网络；该调用只是因为所有提供方共用同一个校验入口而存在。
- **模型选择器**："Ultra (recommended)"（`.ultra`）和 "v3"（`.v3`），按此顺序。
  默认 `.ultra`。所选值以原始值形式持久化在 UserDefaults 键
  `WhisperKey.settings.parakeetModel` 下，与 OpenAI、Groq 的按提供方模型设置一致。
- **提供方构造**：`SettingsStore.makeTranscriptionProvider()` 无条件返回
  `ParakeetProvider(model: parakeetModel)` —— 与需要密钥的提供方不同，它没有
  "尚未配置密钥"的状态，因此该分支永不返回 `nil`。
- **语言**：Language 设置会传入 `transcribe(audio:language:)` 并在那里被忽略
  （每次转写自动检测），如上文所述。
- **费用 = 免费**：`TranscriptionCostEstimator` 对 providerID `parakeetLocal` 显式返回
  `TranscriptionCostEstimate(amount: 0, currency: "USD")` —— 设备端转写免费。
  历史条目与用量计数照常记录，以 `parakeetLocal` 和模型原始值（`ultra` / `v3`）为键，
  用量重置窗口也像 OpenAI、Groq 一样列出这些键。
- **外联**：转写时不发送任何内容。整条路径上唯一的网络调用是首次使用时的
  一次性模型下载（见[模型下载：外联与缓存](#模型下载外联与缓存)）。

## 实际调用的 FluidAudio 0.12.0 API（以编译结果为准）

```swift
import FluidAudio

// 每个进程每个检查点一次 —— 惰性加载，发生在首次转写时：
let models = try await AsrModels.downloadAndLoad(version: .v3)
let asr = AsrManager(config: .default)
try await asr.initialize(models: models)

// 每次转写 —— WAV 字节先写入唯一临时 .wav 文件：
let result = try await asr.transcribe(tempWAVURL, source: .system)   // ASRResult
let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
```

与固定版本包编译一致的精确签名：

| 符号 | 签名 |
| --- | --- |
| `AsrModels.downloadAndLoad` | `static func downloadAndLoad(to: URL? = nil, configuration: MLModelConfiguration? = nil, version: AsrModelVersion = .v3) async throws -> AsrModels` |
| `AsrModelVersion` | `enum AsrModelVersion: Sendable { case v2; case v3 }` |
| `AsrManager` | `public final class AsrManager`，`init(config: ASRConfig = .default)` |
| `AsrManager.initialize` | `func initialize(models: AsrModels) async throws` |
| `AsrManager.transcribe`（文件） | `func transcribe(_ url: URL, source: AudioSource = .system) async throws -> ASRResult` |
| `AudioSource` | `enum AudioSource: Sendable { case microphone; case system }` |
| `ASRResult` | `struct ASRResult: Codable, Sendable`，含 `text: String` |
| `AsrManager.cleanup` | `func cleanup()`（同步） |

0.12.0 中影响本目标设计的事实：

- 不存在 `AudioProcessor` 类型。文件解码与重采样在
  `AsrManager.transcribe(_:source:)` 内部完成（经 `AudioConverter`），
  因此临时文件直接交给该重载，而不是先加载成 `[Float]` 采样。
- `AsrModelVersion` 只有 `.v2` 和 `.v3`（见下文）。
- `AsrManager` 是引用类型且非 `Sendable`；包装 actor 每个检查点持有一个实例，
  每个进程只创建一次，跨多次转写复用。刻意不调用 `cleanup()`，
  使已加载的模型常驻以供复用。

## 模型变体与语言

| `ParakeetModel` | FluidAudio 0.12.0 下的检查点 | HuggingFace 仓库 |
| --- | --- | --- |
| `.ultra`（默认） | `AsrModelVersion.v3` | `FluidInference/parakeet-tdt-0.6b-v3-coreml` |
| `.v3` | `AsrModelVersion.v3` | `FluidInference/parakeet-tdt-0.6b-v3-coreml` |

`AsrModelVersion.ultra` —— moondream 对 v3 的后训练版本，int8 编码器（595 MB），
FluidAudio 文档推荐使用 —— 从 FluidAudio 0.17.3 起才存在。本仓库固定版本为
exactly 0.12.0，该枚举只有 `.v2`/`.v3`，因此在版本固定升级到 0.17.3 之前，
`.ultra` 加载的是 v3 检查点（ultra 正是基于它后训练而来）。
全部映射就是 `ParakeetModel.asrModelVersion` 中的一个 switch；升级固定版本时
只需翻转该 switch，别无其他。若同一进程请求两个变体，它们共享一个引擎，
因为在当前固定版本下它们解析到同一检查点。

语言：25 种欧洲语言 —— bg、hr、cs、da、nl、en、et、fi、fr、de、el、hu、it、
lv、lt、mt、pl、pt、ro、sk、sl、sv、**ru**、**uk**。模型在每次转写时自动检测。
在 M4 Pro 级硬件上批量转写的实时率约为 110 倍。

## 模型下载：外联与缓存

每个检查点的首次 `AsrModels.downloadAndLoad()` 会从 HuggingFace
（`FluidInference/parakeet-tdt-0.6b-v3-coreml`）下载 Core ML 模型并进行
Core ML 编译（冷编译约 20–30 秒）。**这一次性的下载是本目标唯一的网络调用** ——
此后转写完全离线。音频和转写文本绝不离开这台 Mac，也绝不写入日志。

模型缓存位置：

```
~/Library/Application Support/FluidAudio/Models/parakeet-tdt-0.6b-v3-coreml/
    Preprocessor.mlmodelc/
    Encoder.mlmodelc/
    Decoder.mlmodelc/
    JointDecision.mlmodelc/
    parakeet_vocab.json
```

磁盘占用约 480 MB（仅编码器就 445 MB，6-bit LUT 权重）。删除该文件夹会强制重新下载。

## 音频处理

输入为 `AudioEncoder` 产出的 `EncodedAudio`：16 位 PCM WAV（`audio/wav`、`.wav`）。
每次转写把 `EncodedAudio.data` 逐字节写入 `FileManager.temporaryDirectory` 下
唯一的临时 `.wav` 文件，转写后删除 —— 无论成功还是失败。临时文件只存在于单次调用期间。

## 错误映射

本地引擎故障按最接近原则映射到 `TranscriptionError`
（`TranscriptionError` 是应用级错误类型）：

| 故障 | `TranscriptionError` |
| --- | --- |
| 空 `EncodedAudio.data`（不调用引擎） | `clientError(status: 400, message: "Audio data is empty.")` |
| 模型下载期间 `URLError(.timedOut)` | `timedOut` |
| 其他任何 `URLError`（离线、DNS、TLS、连接中断等） | `network` |
| HuggingFace HTTP 429 / 503（`HuggingFaceDownloadError.rateLimited`） | `rateLimit(message:)` |
| HuggingFace HTTP 402 / 403 / 509（配额或仓库策略） | `quotaExceeded(message:)` |
| HuggingFace HTTP 401 | `unauthorized(message:)` |
| HuggingFace HTTP 404 及其他 4xx | `clientError(status:message:)` |
| HuggingFace HTTP 5xx（503 除外） | `serverError(status:message:)` |
| `AsrModelsError.downloadFailed`（无传输层错误的下载失败） | `network` |
| `ASRError.invalidAudioData` —— 引擎判定无效的音频（如不足 1 秒的 16 kHz 音频） | `clientError(status: 400, message: reason)` |
| 其他任何 `ASRError`、`AsrModelsError` 的加载/编译失败、模型缓存或临时文件的 `CocoaError`、无效的 HuggingFace 响应、任何无法识别的错误 | `unknown` |
| 经接缝抛出的 `TranscriptionError` | 原样重新抛出 |
| `CancellationError` | 原样重新抛出（取消不是转写失败） |

所有携带 HTTP 状态码的失败共用同一套状态映射，无论它以
`HuggingFaceDownloadError.downloadFailed(path:underlying:)` 还是裸
`NSError(domain: "HTTP", code:)` 的形式到达；包装型错误递归解包。

## 运行测试

仅单元测试（实况冒烟测试跳过）：

```bash
scripts/verify.sh -t -- --filter ParakeetProviderTests
```

含实况冒烟测试 —— 真实引擎端到端运行，新机器上含一次性模型下载（首次需数分钟）：

```bash
WHISPERKEY_PARAKEET_INTEGRATION=1 scripts/verify.sh -t -- --filter ParakeetProviderTests
```

实况冒烟测试有门控：除非 `WHISPERKEY_PARAKEET_INTEGRATION=1`，否则 `XCTSkip`。
它向真实引擎输入生成的约 2 秒 16 位 WAV 单音，并断言整个管道正常返回、不抛错 ——
即"Parakeet 在这台 Mac 上可用"的证明。其余测试全部通过注入接缝密闭运行。

完整门禁（包构建、全部包测试、应用构建）：

```bash
scripts/verify.sh
```

## 许可证

- FluidAudio 0.12.0：Apache-2.0（包内 `LICENSE`）。
- Parakeet 模型文件（`FluidInference/parakeet-tdt-0.6b-v3-coreml`，源自
  `nvidia/parakeet-tdt-0.6b-v3`）：CC-BY-4.0。模型卡正文中"Apache 2.0"一行
  有误；模型卡元数据与维护者均确认 CC BY 4.0 覆盖该仓库全部文件。
