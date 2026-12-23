<p align="center">
  <a href="./README.zh-CN.md">简体中文</a> ·
  <a href="./README.md">English</a> ·
  <a href="./README.ja.md">日本語</a>
</p>

<div align="center">

<img src="./Resources/LookoutUI/Companion.png" width="112" alt="戴着红拳套的桌面袋鼠">

# lookout

### 开口给 AI 助手派活，进度和结果让袋鼠说给你听

[![版本 0.8.2](https://img.shields.io/badge/lookout-v0.8.2-d9ef3c?labelColor=171717)](./docs/Guide.md)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-383838)](./scripts/build-app.sh)
[![Swift 6](https://img.shields.io/badge/Swift-6-f05138)](./Package.swift)
[![MOSS-Live 1.1](https://img.shields.io/badge/MOSS--Live-1.1-3264C8)](./docs/MOSS.md)
[![Apache 2.0](https://img.shields.io/badge/License-Apache_2.0-467250)](./LICENSE)

**让 Codex 画条龙，再让反重力查新闻。哪个需要你拍板，哪个先来喊你。**

</div>

## 试着说这三句话

> “让 Codex 画一条龙，保存成 SVG。”
>
> “再让反重力帮我查一下今天的新闻。”
>
> “让它只看 AI 相关的，附上原文链接。”

每句等袋鼠回话再接着说。前两句各开一项任务。第三句里的“它”指刚才查新闻的 Antigravity，要求会追加到原任务。想切回去改图，可以说“让画龙的那个把龙改成金色”。有好几项任务容易混淆时，直接说任务编号就行。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="./docs/images/lookout-dark.png">
    <img src="./docs/images/lookout-light.png" width="900" alt="lookout 语音页，袋鼠趴在声波上，下面列出正在执行和等待回复的任务">
  </picture>
  <br>
  <sub>语音页使用示例对话和任务。查看 <a href="./docs/images/lookout-dark.png">深色版</a> · <a href="./docs/images/lookout-light.png">浅色版</a></sub>
</p>

## 为什么做 lookout

一个助手写代码，另一个查资料。你怎么知道写代码的还在跑，还是已经停在一条确认消息上？查资料的写完了，难道还得隔几分钟切回窗口看一次？

lookout 让你交代完就能接着做手上的事。桌面上的袋鼠负责听、问和转达。需要你决定时，它喊你一声。你想知道文件放在哪儿，开口问就行。

## 先跑起来

准备一台运行 **macOS 14 或更高版本**的 Mac、带 Swift 6 的 Xcode，以及至少一个已安装并登录的助手。只用文字派单可以跳过 MOSS。

```sh
git clone https://github.com/kangarooking/lookout.git
cd lookout
./scripts/build-app.sh
open "build/语音监工.app"
```

1. **先试文字。** 点「打字」，选择已登录的助手，在独立的任务文件夹里试一句“只回复准备好了，不修改文件”。到「任务」查看回复。
2. **再试语音。** 在「设置 → 语音」保存自己的 [MOSS API Key](https://platform.moss.cn/app/api-keys/)。点「开启监听」，允许麦克风，然后点名你装好的助手。点「对话记录」核对派单回执。
3. **让它少打扰你。** 在「设置 → 语音」选「只报待答」，只听需要你回答的事和异常。到「设置 → 声音」试听音色。把袋鼠拖到屏幕最右边松手，它会只露出脑袋和拳套。

<details>
<summary>长期使用 Muse 或 Grok Bot，怎样避免给旧版本授权？</summary>

默认构建使用临时签名。如果已有 Apple 开发证书，可以把构建命令换成下面这条。若本机有多张证书，请指定对应的完整签名身份。

```sh
CODE_SIGN_IDENTITY="Apple Development" ./scripts/build-app.sh
```

先退出应用，把构建出的「语音监工.app」移到「应用程序」，从那里打开并授权。以后沿用同一签名身份和安装位置。到「系统设置 → 隐私与安全性 → 辅助功能」开启「语音监工」，再回到应用的「设置 → 助手」核对「已允许辅助功能」。

</details>

## 七个助手怎么接

| 助手 | 连接方式 | 开始前 |
| --- | --- | --- |
| Codex | App Server | 安装并登录 Codex CLI |
| Antigravity、OpenCode、Cursor | ACP | 安装支持 ACP 的对应命令行工具，完成登录 |
| Claude Code | 双向 JSON 消息流 | 登录 Claude Code，了解[权限和问答](./docs/Claude.md) |
| Muse、Grok Bot | macOS 辅助功能 | 打开对应的私人助手或主 Bot 对话，先处理输入框里的草稿 |

默认最多并行跟进 6 项任务，Muse 和 Grok Bot 各限 1 项。需要减少并发或指定命令行工具路径时，参考[本机配置](./docs/Configuration.md)和[配置示例](./config.example.json)。

## 怎么知道它真的派出去了

MOSS-Live 1.1 结合上下文判断你想聊天、派新活，还是补充要求。lookout 在 Mac 上核对目标和权限，调用对应的助手，把回执和结果带回来。**模型也会听错。听到“好的”后，可以到「对话记录」看回执，再到「任务」核对进度。**

| 你看到的状态 | 接下来怎么做 |
| --- | --- |
| 已登记 / 连接中 | 有了任务编号，仍在连接。先别重复派单。 |
| 进行中 / 等待回复 | 命令行助手已开始工作，或桌面助手已确认送达。追加要求时可以用原任务编号。 |
| 等你回复 / 等你授权 | 看清是哪项任务、需要什么权限，再回答。打断播报不会自动同意。 |
| 本轮结束 / 收到回复 | 打开详情检查回复和文件。也可以接着问。 |

lookout 只跟进从这里派出的任务。对 Muse 和 Grok Bot 点「停止跟进」后，原应用可能还在工作。需要取消时，请去原对话确认。

## 哪些内容会发到云端

- **监听和四项共享默认关闭。** 开启监听后，麦克风音频、相关任务摘要和工具结果会发给 MOSS。语音待机期间仍上传音频。MOSS 和各助手分别使用你的账户和额度。
- **共享也能用语音触发。** “我屏幕上有什么”可能发送一次主屏幕截图。“一直看着屏幕”会请求持续共享。摄像头和系统音频也有独立开关。只想保留语音，可以点「停止全部共享」。
- **离开前点「结束监听」。** 这会关闭麦克风和共享，已派的任务继续运行。只关窗口会保持监听。
- **密钥和任务分开存。** MOSS 密钥保存在 macOS 钥匙串。任务文字、回复和路径以明文保存在本机的 `~/Library/Application Support/Lookout/tasks.json`。提交 Issue 前请删除个人信息、密钥和任务内容。

## 文档和开发

[使用指南](./docs/Guide.md) · [配置](./docs/Configuration.md) · [语音、插话与共享](./docs/MOSS.md) · [桌宠建模](./Tools/Roo/README.md) · [TapQ 复用说明](./docs/TapQ.md)

应用和助手连接代码在 [Sources](./Sources)，测试在 [Tests](./Tests)。提交修改前可运行 `swift test`。反馈语音派单问题时，附上 macOS 版本、助手名称、脱敏后的说法和任务状态，方便复现。

## 许可

源代码采用 [Apache-2.0](./LICENSE)。袋鼠形象、模型和字标的使用范围见[项目资源说明](./ASSETS.md)。第三方代码、模型和图标见 [NOTICE](./NOTICE)。
