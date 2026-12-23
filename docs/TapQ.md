# TapQ 源码复用记录

核对的源码是 [spaceamoeba-t/tapq 的提交 ada0cbb2](https://github.com/spaceamoeba-t/tapq/tree/ada0cbb2a73730adceb8ffb2e89eb25791d316ae)。用这个固定版本可以复查本次取舍。上游按 Apache-2.0 发布。

## 直接复用

`Vendor/TapQ/TapQPOSIXSupport/` 保留上游四份 Swift 文件，逐文件比对一致。

| 文件 | 在本项目中的用途 |
| --- | --- |
| ChildProcess.swift | 启动每项任务的本地子进程、收发消息、退出时清理进程组 |
| LineChannel.swift | 按顺序传送子进程发来的行 |
| LineFramer.swift | 将管道的分片字节流还原成完整的消息行 |
| RealPath.swift | 随底层进程模块保留的路径工具 |

两种 CLI 共用这一套进程管理。上层的 `AgentPipe` 单独处理可执行文件路径、环境变量和消息解码，协议层通过 `RPCLink` 接口接入。测试可以替换通信层，无需起真实 Agent。

## 改写与独立实现

- [Codex 适配层](https://github.com/spaceamoeba-t/tapq/tree/ada0cbb2a73730adceb8ffb2e89eb25791d316ae/Sources/TapQKernelCodex) 中的 CodexDelegate、CodexMapper、CodexRPCCodec 和 CodexLaunchSpec 提供了握手、回合、输入与权限请求的参考。上游这一版限定 CLI 0.161 系列。本项目的 CodexSession 和 CodexRequest 已标注来源，改用会话启动回执校验权限，读取账号声明的默认模型，按请求编号处理多问题表单。没有放宽全局 Codex 配置。实测环境为 0.159.2。
- 上游 Gate、SpeechQueue 与播放器区分了“收到请求”和“已经播完”。本项目用 MOSS 的播放事件和 AVAudioPlayerNode 的设备回调来实现。麦克风开始新一句话的时间必须晚于问题播完的时间。任务编号、请求编号和单次决策都由本机校验。播放完成不等于用户已听清。
- AntigravitySession 和 AntigravityForm 按 Google 的 [ACP 接口](https://antigravity.google/docs/ide/extensions/acp/) 单独实现。每个任务一个 agy 进程，分别处理追加指令、取消、单次授权和受支持的表单。
- 语音会话、中文指令校验、并行任务状态、SwiftUI 窗口和菜单栏均在本项目实现。MOSS 协议实现见 [MOSS.md](MOSS.md)。没有引入 TapQ 的模型服务、账号系统或品牌资源。

## 发行

仓库包含顶层 LICENSE、NOTICE 以及上游的 Vendor/TapQ/LICENSE 和 Vendor/TapQ/NOTICE。构建脚本会将声明一起放进 App 资源目录。发布前保留这些文件并核对项目名称、Bundle ID、签名、权限说明和实际支持的 CLI 版本。第三方 CLI、订阅、模型服务和密钥均由使用者自行提供。
