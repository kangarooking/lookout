# Claude Code 接入说明

语音监工通过本机 `claude` CLI 启动独立会话。CLI 路径和登录状态分开检测。已核对 Claude Code 2.1.326 的启动参数。首次使用请在终端运行 `claude auth login` 完成登录。

## 如何使用

1. 在监工选择 Claude Code，先发一条只要求文字回答的任务。使用默认独立文件夹，或选择你信任的项目。[非交互模式](https://code.claude.com/docs/en/headless)会跳过终端里的工作区信任提示。
2. 在同一任务下继续提问或补充要求。[流式输入](https://code.claude.com/docs/en/agent-sdk/streaming-vs-single-mode)允许 Claude 在工具调用结束后接收补充，有时会另起一轮。监工不会自动重新发送已经提交的要求。
3. 工具弹出授权卡时，在 Mac 查看工具名称、工作目录和参数。可以点「仅允许这一次」或「拒绝」。Claude Code 采用[手动权限模式](https://code.claude.com/docs/en/permissions)，监工不提交长期授权。CLI 自身无需确认或已由现有规则放行的操作可能直接执行。工作目录不提供操作系统级隔离。
4. 遇到 [AskUserQuestion](https://code.claude.com/docs/en/agent-sdk/user-input) 时，每个问题单独显示。可以选择选项、输入文字或听完后口头回答。多选请在输入框用英文逗号分隔。全部答完后才会提交。请勿提供密码或密钥。
5. 文件记录来自写入或编辑工具的成功回执。命令创建的文件可能没有记录，请在访达核对。点「停止」会中断并关闭本机会话，已完成的操作会保留。

## 排查问题

- 显示「已检测到 CLI」但派单时要求登录，请在终端检查同一路径的 `claude auth status`。监工使用独立进程，不会自动继承交互式终端设置的 API Key。
- 如 CLI 提示参数无效，请检查 [CLI 参数](https://code.claude.com/docs/en/cli-reference)及版本，确认支持流式输入输出和 `--permission-prompts host`。请勿用跳过审批的参数解决权限问题。
- 协议测试可在源码目录运行 `swift test --filter ClaudeSessionTests`。测试使用本机模拟消息，无需登录或消耗模型额度。
