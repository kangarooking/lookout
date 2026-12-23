<p align="center">
  <a href="./README.zh-CN.md">简体中文</a> ·
  <a href="./README.md">English</a> ·
  <a href="./README.ja.md">日本語</a>
</p>

<div align="center">

<img src="./Resources/LookoutUI/Companion.png" width="112" alt="戴着红拳套的桌面袋鼠">

# lookout

### 开口给 AI 助手派活，进度和结果让袋鼠说给你听

[![版本 0.8.4（构建 30）](https://img.shields.io/badge/lookout-v0.8.4%20build%2030-d9ef3c?labelColor=171717)](./docs/Guide.md)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-383838)](./scripts/build-app.sh)
[![Swift 6](https://img.shields.io/badge/Swift-6-f05138)](./Package.swift)
[![MOSS-Live 1.1](https://img.shields.io/badge/MOSS--Live-1.1-3264C8)](./docs/MOSS.md)
[![Code · Apache 2.0](https://img.shields.io/badge/Code-Apache_2.0-467250)](./LICENSE)

[**袋鼠形象与 logo · 单独授权**](./ASSETS.md)

**让 Codex 画条龙，再让反重力查新闻。哪个需要你拍板，哪个先来喊你。**

</div>

## 试着说这三句话

> “让 Codex 画一条龙，保存成 SVG。”
>
> “再让反重力帮我查一下今天的新闻。”
>
> “让它只看 AI 相关的，附上原文链接。”

每句等袋鼠回话再接着说。前两句各开一项任务。第三句里的“它”指刚才查新闻的 Antigravity。MOSS-Live 1.1 可以结合前文和任务状态，把这句补充整理成“只查 AI 相关的新闻，附上原文链接”，发给原来的助手。想改图，也可以说“让画龙的那个把龙改成金色”。

语音派单只发任务正文。MOSS 会去掉口头停顿和闲聊，保留数字、格式和“先别改文件”等限制。收件人或关键要求不清楚时，它会追问。润色不会替你授权。明确要求重派时，也只转达任务本身，不附故障描述或整段转写。用「打字」派单时，你自己选助手，文字无需经过 MOSS 润色。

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
open build
```

退出旧版，将构建好的「语音监工.app」移到「应用程序」，从那里打开并授权。以后更新也用同一路径。

1. **先试文字。** 点「打字」，选择已登录的助手，试一句“只回复准备好了，不修改文件”。到「任务」查看回复。
2. **再试语音。** 在「设置 → 语音」保存自己的 [MOSS API Key](https://platform.moss.cn/app/api-keys/)。点「开启监听」，允许麦克风，然后点名你装好的助手。点「对话记录」核对派单回执。
3. **让它少打扰你。** 在「设置 → 语音」选「只报待答」，只听需要你回答的事和异常。到「设置 → 声音」试听音色。把袋鼠拖到屏幕最右边松手，它会只露出脑袋和拳套。

<details>
<summary>怎样检查权限，避免更新后重复授权？</summary>

「设置 → 权限」可重新检查麦克风、摄像头、屏幕与系统音频录制、辅助功能和系统通知。检查不会启动采集。截图、实时屏幕和系统音频都需要先通过 ScreenCaptureKit 查找主显示器。只开系统音频时不发送画面。通知开关在「设置 → 语音」。钥匙串访问和工作目录选择单独处理。

首次构建默认使用临时签名。有 Apple 开发证书时，可用下方命令指定证书。

```sh
CODE_SIGN_IDENTITY="Apple Development" ./scripts/build-app.sh
```

若「应用程序」中的版本已用证书签名，后续构建默认沿用该证书，无法匹配时会停止。

改过权限仍无效时，按 ⌘Q 退出并重新打开。若系统对应列表支持增删，只移除旧的「语音监工」条目，再添加 `/Applications/语音监工.app`。详见[权限排查](./docs/Guide.md#检查权限)。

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

lookout 在 Mac 上核对收件人和权限，联系助手并接收回执。**模型也会听错。听到“好的”后，可以到「对话记录」看派单回执，再到「任务」核对编号和正文。**

| 你看到的状态 | 接下来怎么做 |
| --- | --- |
| 已登记 / 连接中 | 有了任务编号，仍在连接。先别重复派单。 |
| 进行中 / 等待回复 | 命令行助手已开始工作，或桌面助手已确认送达。追加要求时可以用原任务编号。 |
| 等你回复 / 等你授权 | 看清是哪项任务、需要什么权限，再回答。打断播报不会自动同意。 |
| 本轮结束 / 收到回复 | 打开详情检查回复和文件。也可以接着问。 |

**Muse 和 Grok Bot 收到的只有正文。** lookout 不加任务标记，也不要求助手套用回复模板。看到同一对话里新发出的消息与正文一致，才确认送达。等后面的助手回复稳定，再把内容放进任务详情。收到追问后，在原任务里补充即可。权限请在原应用确认。

如果你在原对话又发了消息、切换了聊天，或迟迟没收到回执，请先回原应用核对。lookout 不会自动重发。输入框里已有的草稿会保留。输入框只有空白且能安全处理时，可以继续预填。客户端仍不接受时，请手动移除空白。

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

源代码适用 [Apache-2.0](./LICENSE)。袋鼠形象、三维模型、像素头像、字标和应用图标适用[品牌素材使用条款](./ASSETS.md)。可以在本机编译和使用 lookout、向原项目提交改进，也可以在测评或教程中展示实际使用画面。

**要发布自己的版本？** 未经事先书面许可，请先移除或替换品牌素材，包括预览图中的品牌内容。免费发布和改色、改造后再发布也适用。第三方许可见 [NOTICE](./NOTICE)。
