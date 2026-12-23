<p align="center">
  <a href="./README.zh-CN.md">简体中文</a> ·
  <a href="./README.md">English</a> ·
  <a href="./README.ja.md">日本語</a>
</p>

<div align="center">

<img src="./Resources/LookoutUI/Companion.png" width="112" alt="The lookout desktop kangaroo in red boxing gloves">

# lookout

### Give your AI agents work by voice and hear back from a kangaroo on your Mac

[![lookout 0.8.2](https://img.shields.io/badge/lookout-v0.8.2-d9ef3c?labelColor=171717)](./docs/Guide.md)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-383838)](./scripts/build-app.sh)
[![Swift 6](https://img.shields.io/badge/Swift-6-f05138)](./Package.swift)
[![MOSS-Live 1.1](https://img.shields.io/badge/MOSS--Live-1.1-3264C8)](./docs/MOSS.md)
[![Apache 2.0](https://img.shields.io/badge/License-Apache_2.0-467250)](./LICENSE)

**Ask Codex to draw a dragon and Antigravity to check the news. When either needs you, the kangaroo speaks up.**

</div>

## Two tasks in three sentences

The app uses a Chinese interface and is designed for spoken Mandarin. Try these requests one at a time, waiting for a reply after each.

> “让 Codex 画一条龙，保存成 SVG。”<br>
> Ask Codex to draw a dragon and save it as an SVG.
>
> “再让反重力帮我查一下今天的新闻。”<br>
> Have Antigravity check today’s news, too.
>
> “让它只看 AI 相关的，附上原文链接。”<br>
> Ask it to focus on AI and include links to the original stories.

The first two requests start separate tasks. The third updates the news search. You can also refer back to the drawing by asking for a gold dragon, or use a task number when several jobs sound alike.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="./docs/images/lookout-dark.png">
    <img src="./docs/images/lookout-light.png" width="900" alt="The lookout voice screen with a live waveform, the kangaroo and two tasks, one waiting for a reply">
  </picture>
  <br>
  <sub>Voice screen with sample data · <a href="./docs/images/lookout-dark.png">Dark</a> · <a href="./docs/images/lookout-light.png">Light</a></sub>
</p>

## Why build lookout?

One agent is writing code. Another is gathering sources. How long has the first one been waiting for permission to run a command? Has the second one finished yet?

With lookout, you can leave both windows in the background. The kangaroo reads out updates, asks for decisions and tells you when results are ready. You can interrupt a report to ask where a file went or give another agent work.

## Quick start

You need **macOS 14 or later**, Xcode with Swift 6, and at least one supported agent installed and signed in. Text tasks work without a MOSS key.

```sh
git clone https://github.com/kangarooking/lookout.git
cd lookout
./scripts/build-app.sh
open "build/语音监工.app"
```

1. **Try a text task.** Click **打字** (Type), choose your agent and use a separate task folder. Try “Reply with ready and leave all files untouched.” Check **任务** (Tasks) for the reply.
2. **Try voice.** Save your [MOSS API key](https://platform.moss.cn/app/api-keys/) under **设置 → 语音** (Settings → Voice). Click **开启监听** (Start listening), allow microphone access and name an agent you have installed. Check **对话记录** (Conversation history) for the receipt.
3. **Choose when to hear from it.** Under **设置 → 语音**, select **只报待答** for questions and errors only. Preview voices under **设置 → 声音**. Drag the kangaroo to the right edge of the screen to leave just its head and gloves peeking out.

<details>
<summary>Keeping Accessibility access consistent for Muse and Grok Bot</summary>

The build script uses ad hoc signing by default. If you have an Apple development certificate, replace the build command with the following. Use the full signing identity if you have multiple matching certificates.

```sh
CODE_SIGN_IDENTITY="Apple Development" ./scripts/build-app.sh
```

Quit the app and move the built **语音监工.app** to Applications. Launch it there before granting access. Keep the same signing identity and location for updates. Enable **语音监工** under **System Settings → Privacy &amp; Security → Accessibility**. In the app, check **设置 → 助手** for **已允许辅助功能** (Accessibility allowed).

</details>

## Supported agents

| Agent | Connection | Setup |
| --- | --- | --- |
| Codex | App Server | Install and sign in to Codex CLI |
| Antigravity, OpenCode, Cursor | ACP | Install each agent’s ACP-capable CLI and sign in |
| Claude Code | Bidirectional JSON stream | Sign in and review [permissions and questions](./docs/Claude.md) |
| Muse, Grok Bot | macOS Accessibility | Open your private assistant or main bot chat and save any drafts elsewhere first |

The default limit is six concurrent tasks, with one at a time for each desktop agent. See [local configuration](./docs/Configuration.md) and the [example file](./config.example.json) to lower the limit or specify executable paths.

## Did the agent get the task?

MOSS-Live 1.1 uses the conversation to decide whether to answer, start a job or update an existing one. On your Mac, lookout checks the target and permissions, contacts the agent and collects receipts and results. **Voice recognition can get a name wrong. Check the receipt and the task number before repeating a request.**

| What you see | What it means |
| --- | --- |
| 已登记 / 连接中 | A task number exists. The connection is still pending. |
| 进行中 / 等待回复 | A CLI agent has started, or lookout has confirmed delivery in the desktop chat. |
| 等你回复 / 等你授权 | Check the task and requested action before answering. Interrupting the spoken prompt grants no permission. |
| 本轮结束 / 收到回复 | Open the task to review the reply and verify any files. You can ask a follow-up. |

lookout only follows tasks you start through it. **停止跟进** stops tracking a Muse or Grok Bot conversation. To cancel the work itself, check the original chat.

## What leaves your Mac?

- **Listening and all four sharing controls start off.** While listening, lookout sends microphone audio, relevant task summaries and tool results to MOSS. Audio continues in standby. MOSS and each agent use your own accounts and quotas.
- **Speech can trigger sharing.** Asking what is on your screen can send a screenshot of the main display. Asking lookout to keep watching requests continuous sharing. Camera and system audio have separate controls. **停止全部共享** stops sharing while keeping voice active.
- **Click 结束监听 (Stop listening) when done.** This stops the microphone and sharing while tasks continue. Closing the window alone leaves listening active.
- **Local storage.** The MOSS key stays in macOS Keychain. Task text, replies and paths are stored in plain text at `~/Library/Application Support/Lookout/tasks.json`. Remove personal data, keys and task content before filing an issue.

## Documentation and development

The detailed guides are in Chinese. See the [user guide](./docs/Guide.md), [configuration](./docs/Configuration.md), [voice, interruptions and sharing](./docs/MOSS.md), [kangaroo model](./Tools/Roo/README.md) and [TapQ credits](./docs/TapQ.md).

Explore [Sources](./Sources) and [Tests](./Tests). Run `swift test` before submitting a change. For a routing issue, include your macOS version, the agent name, an anonymized request and the task status.

## License

The source code is licensed under [Apache-2.0](./LICENSE). Separate [asset terms](./ASSETS.md) cover the kangaroo artwork, model and wordmark. See [NOTICE](./NOTICE) for third-party code, models and icons.
