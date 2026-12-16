# dsh-doubao-cli

DeepSeek Harness（DSH）插件：让 DSH 通过桌面 UI 自动化驱动本机的**豆包工作版**客户端——发一项任务、等它做完、把回复文字读回来。

适配 **DSH 0.3.0-rc.2**（`engines.dsh: ^0.3.0-rc.2`，`peerDependencies.@deepseek-ai/dsh-tools: ^0.3.0-rc.2`），仅支持 **Windows**。

## 原理

本质是 GUI 自动化，不调用豆包的 API / SDK：

1. DSH 工具 `doubao_task` 启动 PowerShell 7 运行插件自带的 `scripts/doubao.ps1`。
2. 脚本用 Win32 API 找到标题含“豆包”的主窗口并切到前台，点击输入框，把文字写入剪贴板后粘贴、回车发送。
3. 轮询聊天区域截图指纹，连续约 15 秒画面不变即判定回复结束。
4. 在聊天区 Ctrl+A → Ctrl+C，从剪贴板取回已渲染的会话文本，截出本次回复输出 JSON。
5. 插件把 JSON 里的回复整理后返回给 DSH。

## 安装

要求：

- Windows 10/11，已安装 PowerShell 7（`pwsh`）
- 已安装并登录豆包桌面客户端（工作版）

从 GitHub 安装（任选其一）：

- 在 DSH **插件** 页点「添加插件」，输入 `github:namlessqqq/dsh-doubao-cli`
- 或输入仓库地址 `https://github.com/namlessqqq/dsh-doubao-cli`
- 或直接安装 Release 里的压缩包：`https://github.com/namlessqqq/dsh-doubao-cli/releases/download/v0.2.0/dsh-doubao-cli-0.2.0.tgz`

命令行（DSH CLI）：

```bash
dsh plugin --profile <profile> add github:namlessqqq/dsh-doubao-cli
```

## 提供的工具

| 工具 | 作用 |
| --- | --- |
| `doubao_task` | 把任务发给豆包当前会话，等回复并返回。参数：`prompt`（必填）、`timeout`（默认 180 秒，30–1800）、`newSession`（默认 false，先新建会话） |
| `doubao_status` | 查看豆包是否在运行、窗口在哪 |
| `doubao_start` | 启动豆包客户端（已在运行则切前台） |

`doubao_task` 返回一段 JSON 字符串，例如：

```json
{"ok":true,"settled":true,"elapsed":42,"reply":"……"}
```

失败时 `ok` 为 `false`，并带上 `exitCode`、`error`、`stdoutTail`、`stderrTail` 方便排查。

## 环境变量

| 变量 | 说明 |
| --- | --- |
| `DSH_PWSH` | 指定 `pwsh.exe` 路径（默认自动查找） |
| `DSH_DOUBAO_SCRIPT` | 指定自定义的 `doubao.ps1` 路径（默认用插件内置的 `scripts/doubao.ps1`） |
| `DOUBAO_EXE` | 豆包客户端的 `Doubao.exe` 路径（默认按常见安装位置查找） |

## 限制与注意事项

- 运行时会**占用前台键鼠和剪贴板**，期间不要操作鼠标键盘；任务一般需要 1–3 分钟。
- 依赖窗口尺寸和固定比例坐标；豆包客户端大改版后坐标可能失效。
- “回复结束”靠画面静止判断：长思考、长时间停顿可能被提前判为结束；超时会返回已拿到的部分并带 `settled: false`。
- 只能读到界面已渲染出来的文字，超长回复可能被截断。
- 会把消息真的发到豆包当前打开的会话；需要干净上下文时设 `newSession: true`。

## 更新记录

- **0.2.0**：适配 DSH 0.3.0-rc.2（改用 `defineTool` + 显式 `required` 参数 schema，注册收到 `tools` 服务后自动绑定）；内置 `scripts/doubao.ps1`，不再依赖本机绝对路径；文字改由临时文件传给脚本，避免命令行转义问题；支持 `AbortSignal` 取消；`newSession` 改用 `new` 命令真正新建会话；补充 README、LICENSE、locale 元数据。
- **0.1.0**：初版（DSH 0.2.x）。

## License

MIT