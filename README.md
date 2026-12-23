<p align="center"><img src="Resources/LookoutUI/Companion.png" width="148" alt="戴着红色拳套的 Lookout 袋鼠"></p>

# Lookout · 语音监工

在 Mac 上用自然语言把任务交给不同的 AI 助手。袋鼠会在桌面上等候，遇到需要你决定的事就来问你，任务结束后可以直接读出结果。

> “让 Codex 做一个离线番茄钟。”
>
> “再让反重力查一下今天的新闻。”
>
> “让它只查 AI 相关的，附上原文链接。”

MOSS-Live 负责对话和理解指代。Lookout 在本机核对收件人、任务和权限，再把指令送给你已登录的助手。**任务页能看到任务编号、实际回执和结果。** 语音识别和意图判断可能出错，听到模型回答时，仍请以任务记录为准。

| 助手 | 连接方式 |
| --- | --- |
| Codex | App Server |
| Antigravity、OpenCode、Cursor | ACP |
| Claude Code | 双向 JSON 消息流 |
| Muse、Grok Bot | Mac 桌面应用，需要辅助功能权限 |

## 在 Mac 上运行

需要 macOS 14 或更高版本，以及包含 Swift 6 的 Xcode。先安装并登录至少一个助手，再在仓库根目录运行以下命令。

```sh
swift test
./scripts/build-app.sh
open "build/语音监工.app"
```

- **先用文字试试**　打开「打字」，选一个助手，在空目录里试一条简单指令。文字派单无需 MOSS 密钥。
- **开启语音**　在「设置 → 语音」填入自己的 [MOSS API Key](https://platform.moss.cn/app/api-keys/)。回到主页点「开启监听」。想听任务结果可选「关键进展」。
- **设置并行数量和助手路径**　默认会自动查找命令行工具。可按 [配置说明](docs/Configuration.md) 使用 [配置示例](config.example.json)，无需改源码。
- **使用桌面助手**　先打开目标对话，确认输入框里没有草稿。应用升级重新签名后，macOS 可能要求再次授权。详见 [使用指南](docs/Guide.md#用-muse-和-grok-bot-派活)。

## 隐私和费用

语音监听、摄像头、截屏、持续屏幕共享和系统音频默认关闭。开启监听后，音频和对话所需的任务信息会传给 MOSS。对话中的共享请求也可能触发采集。**结束时请点「结束监听」**，只关闭窗口仍会保持连接。任务和回复会保存在本机。MOSS 和各助手分别使用自己的账户与额度。

API Key 保存在 macOS 钥匙串。仓库不含密钥或本机配置。不要把个人配置、任务日志或录音提交到仓库或贴进 Issue。

## 文档与许可

[完整使用指南](docs/Guide.md) · [配置](docs/Configuration.md) · [语音与共享](docs/MOSS.md) · [Claude Code](docs/Claude.md) · [桌宠建模](Tools/Roo/README.md) · [TapQ 复用说明](docs/TapQ.md)

代码采用 [Apache-2.0](LICENSE)。袋鼠和字标的使用范围见 [项目资源说明](ASSETS.md)。第三方代码、模型和图标的来源与许可见 [NOTICE](NOTICE)。
