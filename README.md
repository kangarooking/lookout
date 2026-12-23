<p align="center">
  <a href="./README.zh-CN.md">简体中文</a> ·
  <a href="./README.md">English</a> ·
  <a href="./README.ja.md">日本語</a>
</p>

<div align="center">

<img src="./Resources/LookoutUI/Companion.png" width="112" alt="The lookout desktop kangaroo in red boxing gloves">

# lookout

### Give your AI agents work by voice and hear back from a kangaroo on your Mac

[![lookout 0.8.4 (build 30)](https://img.shields.io/badge/lookout-v0.8.4%20build%2030-d9ef3c?labelColor=171717)](./docs/Guide.md)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-383838)](./scripts/build-app.sh)
[![Swift 6](https://img.shields.io/badge/Swift-6-f05138)](./Package.swift)
[![MOSS-Live 1.1](https://img.shields.io/badge/MOSS--Live-1.1-3264C8)](./docs/MOSS.md)
[![Code · Apache 2.0](https://img.shields.io/badge/Code-Apache_2.0-467250)](./LICENSE)

[**Kangaroo and logos · separate terms**](./ASSETS.md)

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

The first two requests start separate tasks. MOSS-Live 1.1 uses the conversation and task status to work out who “it” refers to. The third request goes to Antigravity as a follow-up to the news search. You can switch back to the drawing by asking for a gold dragon.

For voice tasks, MOSS removes filler and small talk while keeping details such as numbers, output formats and limits on file changes. It asks when the recipient or a key requirement is unclear. Rewording a request grants no extra permissions. If you explicitly ask to send a task again, the agent gets the task itself, without the error discussion or raw transcript. In **打字** (Type), you choose the agent and send your own wording without MOSS rewriting it.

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
open build
```

Quit any running copy. Move **语音监工.app** from the build folder to Applications and launch it there before granting access. Use the same location for updates.

1. **Try a text task.** Click **打字** (Type), choose your agent and enter a task. Try “Reply with ready and leave all files untouched.” Check **任务** (Tasks) for the reply.
2. **Try voice.** Save your [MOSS API key](https://platform.moss.cn/app/api-keys/) under **设置 → 语音** (Settings → Voice). Click **开启监听** (Start listening), allow microphone access and name an agent you have installed. Check **对话记录** (Conversation history) for the receipt.
3. **Choose when to hear from it.** Under **设置 → 语音**, select **只报待答** for questions and errors only. Preview voices under **设置 → 声音**. Drag the kangaroo to the right edge of the screen to leave just its head and gloves peeking out.

<details>
<summary>How do I check permissions and keep them across updates?</summary>

Under **设置 → 权限** (Settings → Permissions), recheck the microphone, camera, Screen &amp; System Audio Recording, Accessibility and notifications. Checking permissions leaves all capture devices and streams in their current state. Screenshots, live screen sharing and system audio all use ScreenCaptureKit to find the main display. Audio-only sharing sends no images. The notification toggle is under **设置 → 语音**. Keychain access and workspace selection are handled separately.

First builds use ad hoc signing by default. If you have an Apple development certificate, you can select it for your first build.

```sh
CODE_SIGN_IDENTITY="Apple Development" ./scripts/build-app.sh
```

If the installed app in Applications has a signing certificate, subsequent builds reuse it by default and stop if they cannot match it.

If a permission change has no effect, quit with ⌘Q and reopen. If that specific system list allows edits, remove only the stale **语音监工** entry and add `/Applications/语音监工.app` again.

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

On your Mac, lookout checks the target and permissions, contacts the agent and collects receipts and results. **Voice recognition can get a name wrong. Check the receipt, task number and wording before repeating a request.**

| What you see | What it means |
| --- | --- |
| 已登记 / 连接中 | A task number exists. The connection is still pending. |
| 进行中 / 等待回复 | A CLI agent has started, or lookout has confirmed delivery in the desktop chat. |
| 等你回复 / 等你授权 | Check the task and requested action before answering. Interrupting the spoken prompt grants no permission. |
| 本轮结束 / 收到回复 | Open the task to review the reply and verify any files. You can ask a follow-up. |

**Muse and Grok Bot receive just the task text.** lookout adds no tracking markers or reply template. It confirms delivery when a new outgoing message matches the task in the same chat, then waits for the subsequent assistant reply to stabilize before showing it. If the assistant asks a question, respond in the same task. Handle permissions in the original app.

If you send another message directly, switch chats or get no receipt, check the original app. lookout never resends automatically. It preserves existing drafts and can proceed with a whitespace-only field when safe. If the client still rejects the text, clear the whitespace manually.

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

The [Apache-2.0 license](./LICENSE) covers the source code. The [brand terms](./ASSETS.md) cover the kangaroo, its 3D artwork, the pixel mark, wordmark and app icon. You may build and run lookout locally, contribute upstream and show the app in context in reviews or tutorials.

**Publishing your own build?** Remove or replace the brand assets first, including in previews, unless you have prior written permission. This also applies to free downloads and adapted artwork. See [NOTICE](./NOTICE) for third-party licenses.
