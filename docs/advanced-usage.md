# 捎信转发规则与模板参考

[返回使用说明](../README.md)

日常使用可直接套用内置模板。本文供需要自定义消息格式、了解规则细节或排查数据问题的用户参考。

## 转发规则

规则按 App 的 Bundle ID 匹配，不区分大小写。匹配顺序如下：

| 条件 | 行为 |
| --- | --- |
| 总开关「转发」关闭 | 继续读取并显示新通知和 Agent 回复，不发送 |
| App 已有独立规则，且规则开启 | 仅发送到该规则选中的、已启用的 Webhook |
| App 已有独立规则，但规则关闭 | 不发送，也不会回退到默认规则 |
| App 没有独立规则 | 使用默认规则；默认规则关闭时不发送 |

App 规则和默认规则都支持多个目标；同一条规则内重复选择的目标只发送一次。

应用默认每秒检查一次通知数据库。首次成功连接时记录当前位置，仅转发此后新增的通知；「最近通知」会加载最多 50 条历史通知用于查看，随后随新通知更新，最多保留 100 条。**历史通知不会自动补发，暂停转发期间读取的通知也不会在恢复后补发。**

## Agent 回复

「Agent 回复」直接从本机会话中读取已完成的回复，不依赖系统通知。每个来源都有独立的文件夹授权、开关和接收目标，默认均关闭。App 规则和默认规则不会自动接收会话内容。

| 来源 | 授权目录 | 取哪条记录 |
| --- | --- | --- |
| Codex | `~/.codex/sessions` | 按年、月、日存放的 `rollout-*.jsonl`，取 `task_complete` 中的 `last_agent_message` |
| Claude Code | `~/.claude/projects` | 项目目录下的会话 JSONL，取 `assistant` 且 `stop_reason=end_turn` 的文本块 |
| DSH | `~/.dsh/sessions` | 读取 `session.v4.jsonl.zstd` 或 `session.jsonl.zstd`，等到 `turn/end` 标记为 `completed` 后取最后一条回答，跳过克隆的历史 |
| Pi | `~/.pi/agent/sessions` | 项目目录下的[会话 JSONL](https://docs.pi.dev/latest/session-format)，取 `assistant` 且 `stopReason=stop` 的文本块 |
| OpenCode | `~/.local/share/opencode` | 只读查询 `opencode.db`，按消息 ID 拼接主会话中 `finish=stop` 的最终文本块 |
| Cursor | `~/.cursor/projects` | 项目目录下的 `agent-transcripts/<UUID>/<UUID>.jsonl`，取成功的 `turn_ended` 前一条助手回复 |

- 在「Agent 回复」点「授权并开启…」后，等状态变为「正在接收新回复」。此后每个项目的新回复都可在「最近通知 → 查看回复」中查看、复制。审批提示和中途进度仍由原来的系统通知规则处理，两种来源同时开启可能重复提醒。
- 「预览最近回复」仅在本机查找一条历史回复，不转发、不写入最近通知。文件来源最多检查最近更新的 32 个会话。普通 JSONL 每个文件取末尾 1 MiB，Codex 和 Pi 另读首行。DSH 从首帧流式解压，应用已内置解压库。OpenCode 直接查询数据库。过长的轮次或大量子会话可能让预览缺少字段或找不到结果。
- 在对应工具下选择「转发到」才会发送。关闭转发总开关仍可在本机查看，关闭工具开关会停止读取，撤销授权还会移除该工具的目标。恢复后不会补发。已发到接收端的消息无法撤回。
- 新回复沿用已有模板。`{{appName}}` 是工具名，`{{title}}` 组合可用的项目名、模型和耗时，`{{body}}` 是完整回复，`{{threadID}}` 是会话 ID，`{{notificationID}}` 是轮次或消息 ID。可在「WebHook → 预览和测试」切换示例数据，测试消息不会使用真实对话。
- 企业微信机器人标准地址下的 Agent 文本、Markdown 消息按渲染后的内容分别以 2,000 和 4,000 个 UTF-8 字节为分段预算，超长时依次发送并编号。Markdown V2 会尽量让表格和代码块保持完整，跨段时补上表头或代码围栏。表头过长或单行超限时，按完整字符拆分，排版可能中断。
- 某段失败后停止。转发详情可切换查看每段请求，平台返回展示最后发出的一段。其他平台按原模板发送，请留意平台限制。

### 自建 WebHook

可套用「Agent 回复 · JSON」模板。若还需要最终回复的单行 JSONL，在模板中显式加入 `{{agentJSONL}}`。下面的 `line` 是 JSON 字符串，接收端可再解析一次。

```json
{
  "agent": "{{appName}}",
  "project": "{{agentProject}}",
  "model": "{{agentModel}}",
  "duration": "{{agentDuration}}",
  "tools": "{{agentToolCount}}",
  "reply": "{{body}}",
  "line": "{{agentJSONL}}"
}
```

「回复 JSONL」提供单条回复记录。捎信会过滤非正文内容，例如推理块和工具参数。OpenCode 的记录由数据库中的角色、正文和完成时间生成。回复仍可能包含项目资料、路径或会话标识。

内置模板不会附带本轮提问、会话标题或 JSONL。仅在希望接收端看到这些信息时，手动添加 `{{agentPrompt}}`、`{{agentSessionTitle}}` 或 `{{agentJSONL}}`。用同一个 WebHook 接收不同工具的回复时，模板对所有这些来源生效。

## 消息模板

### 基本用法

使用 `{{字段名}}` 插入通知内容，例如 `{{title}}` 或 `{{标题}}`。模板编辑器支持输入 `@` 选择字段，也可以使用「插入字段」菜单。预览使用示例通知，不会发送网络请求。

纯文本示例：

```text
【{{appName}}】{{title}}
{{body}}
{{date|datetime}}
```

通用 JSON 示例：

```json
{
  "app": "{{appName}}",
  "bundleID": "{{bundleID}}",
  "title": "{{title}}",
  "body": "{{body}}",
  "receivedAt": "{{date}}"
}
```

### 企业微信 Markdown V2

在「WebHook → 套用模板」选择「企业微信 · Markdown V2」。在「预览和测试」切换到「Agent 回复」，可用自带的表格、列表和代码块示例检查排版。

```json
{
  "msgtype": "markdown_v2",
  "markdown_v2": {
    "content": "**【{{appName}}】{{title|oneline}}**\n\n{{body}}"
  }
}
```

- 向企业微信标准机器人地址发送 Agent 回复时，捎信会自动识别 0.1 系列和 0.2.0 原样保存的内置 Markdown 模板，按 V2 预览和发送。旧版带时间的模板会把工具名和时间移到标题下方，避免这行信息在卡片底部被裁切。已保存的模板内容和系统通知格式保持原样。
- 自定义旧版模板继续使用原格式。切换到 V2 时，将 `msgtype` 的值和消息对象的键都改成 `markdown_v2`。正文用 `{{body}}` 单独成段，避免用 `{{body|quote}}` 把整个表格或代码块放进引用。V2 不支持旧版的字体颜色和 @ 成员语法，较旧的客户端会显示纯文本。详见[企业微信消息推送配置说明](https://developer.work.weixin.qq.com/document/path/99110)。
- Agent 回复中的 HTTP 和 HTTPS 图片保留原链接，显示效果取决于企微客户端能否访问图片。Mac 本地图片在消息中以图片说明和「未附图片」标记代替。捎信不会读取或上传图片文件，本机的回复原文保持不变。

### 发送格式

- 忽略开头空白后，以 `{` 或 `[` 开头的模板按 JSON 处理；以 `{{字段}}` 开头的模板仍按纯文本处理。
- JSON 模板中的字段会自动转义引号、换行等字符，渲染结果必须是合法 JSON。**请将占位符放在 JSON 字符串的双引号内**，例如 `"body": "{{body}}"`。
- JSON 使用 `application/json; charset=utf-8`，纯文本使用 `text/plain; charset=utf-8`，统一通过 HTTP `POST` 发送。
- 缺失字段替换为空字符串；无法识别的字段、格式或非法 JSON 会使本次发送失败，并显示原因。
- 常用模板在套用时复制到 Webhook。之后修改或删除常用模板，不会同步改变已经套用的内容。

### 可用字段

| 字段名 | 中文名称 | 内容 |
| --- | --- | --- |
| `appName` | App 名称 | 根据 Bundle ID 查找的应用显示名 |
| `bundleID` | App Bundle ID | 来源应用的标识 |
| `title` | 标题 | 通知标题 |
| `subtitle` | 副标题 | 通知副标题 |
| `body` | 正文 | 通知正文 |
| `date` | 通知时间 | ISO 8601 格式的时间 |
| `notificationID` | 通知 ID | 通知标识 |
| `threadID` | 分组 ID | 通知所属的会话或分组 |
| `category` | 类别 | 通知类别标识 |
| `interruptionLevel` | 中断级别 | 被动、普通、时间敏感或紧急 |
| `sound` | 声音 | 通知声音名称 |
| `badge` | 角标数 | 应用角标数字的文本形式 |
| `attachments` | 附件 | 附件元数据的文本描述，不会上传附件文件 |
| `userInfo` | 自定义数据 | 应用附带数据的文本描述 |
| `sender` | 发送人 | 通知中可解析的发送人信息 |
| `agentReply` | 完整回复 | 等同于 Agent 消息的 `body`，系统通知中为空 |
| `agentProject` | 项目名 | 工作目录的最后一级名称 |
| `agentModel` | 模型 | 当前轮次记录的模型 |
| `agentDuration` | 本轮耗时 | Codex 记录的耗时，或根据 DSH、Pi、OpenCode 的本轮时间计算 |
| `agentTokens` | 本轮 Token 数 | Codex 的 `turn_token_usage.total_tokens`，或 DSH、Pi 本轮各次模型调用的用量合计 |
| `agentSessionTitle` | 会话标题 | 来源记录的标题，可能包含提问内容 |
| `agentToolCount` | 工具调用次数 | 本轮能确定的调用次数，不包含工具参数和结果 |
| `agentPrompt` | 本轮提问 | 能与最终回复对应的用户提问，可能包含私人信息 |
| `agentSessionID` | 会话 ID | 主会话标识 |
| `agentJSONL` | 回复 JSONL | 单条最终回复记录，可能包含本机路径等信息 |

字段是否存在、内容是否完整，取决于来源 App 和系统保存的记录。所有字段都以文本替换，`attachments` 和 `userInfo` 也不会直接嵌入为 JSON 对象。

### 格式化

在字段后加 `|格式`，每个占位符支持一个格式。日期和时间格式使用本机时区。

| 写法 | 效果 |
| --- | --- |
| `{{date\|time}}` | `09:30` |
| `{{date\|date}}` | `2026-11-09` |
| `{{date\|datetime}}` | `11-09 09:30` |
| `{{body\|quote}}` | 每行前添加 `> `，用于 Markdown 引用块 |
| `{{body\|oneline}}` | 移除空行，并用空格连接其余各行 |

## 权限与数据

应用通过 SQLite 只读连接访问系统通知数据库，不修改通知记录。打包后的应用启用 App Sandbox；文件夹授权使用安全作用域书签保存。由于 SQLite 的 WAL / 共享内存访问需求，沙盒声明的用户所选文件权限为读写，但业务逻辑只读取通知。

本机读取到的通知可能包含私人消息、验证码或其他敏感内容。请按需选择来源 App、模板字段和可信的接收地址，优先使用 HTTPS。程序不依赖项目方的云端服务，消息按配置直接发送给接收端。

捎信（SendWord）沿用原有的 Bundle ID 和数据目录，保留已有配置与授权书签。以下路径中的 `notify-relay` 是兼容历史安装的内部名称，默认存储位置为：

```text
~/Library/Containers/com.oie0um.notify-relay/Data/Library/
├── Application Support/notify-relay/config.json
└── Logs/notify-relay/diagnostics.log
```

- `config.json` 保存规则、Webhook 地址和常用模板，**以明文存储**，没有使用钥匙串。Webhook 地址可能包含密钥，请勿将配置文件提交到仓库。
- `diagnostics.log` 记录授权、读取状态及来源 App 等诊断信息；正常诊断记录不写入通知标题和正文。
- 最近通知和转发结果保存在进程内存中；应用重启后会重新读取系统中的最近通知。
- 首次使用沙盒版本时，如果容器内没有配置，程序会尝试从旧位置 `~/Library/Application Support/notify-relay/config.json` 复制配置。

可以在「系统通知 → 技术细节」中撤销保存的文件夹授权。若还开启了完全磁盘访问权限，需要在系统设置中另行关闭。

Agent 会话目录使用单独的只读安全书签，在「Agent 回复」中撤销。回复、单条 JSONL 和发送详情只保存在内存中。捎信不会把会话发给额外的 AI 服务。

## 已知限制

- 通知读取依赖 macOS 的系统通知数据库结构，系统更新可能影响兼容性。最低部署版本不代表所有系统版本和来源 App 都已完成验证。
- 应用需要保持运行才能转发；可在「通用」中开启「登录 Mac 时自动启动」。电脑睡眠或应用退出后无法继续转发。
- 暂不支持飞书、钉钉机器人的签名校验，也没有自定义 HTTP 请求头或认证配置。
- 暂无发送失败自动重试、持久化发送队列或限流，接收平台的消息长度和频率限制仍然适用。
- Agent 回复仅支持上表中的本地目录和记录格式。JSONL 单行超过 1 MiB、缺少完成标志或会话 ID 与文件名不符时跳过。监听中途才开始、分支不连续、工具版本变化或来源没有记录的字段可能为空。不会上传通知附件或整个会话文件。
- Cursor 的这类记录没有单条消息时间，捎信用文件修改时间显示。监听中导入修改时间已刷新的旧会话，可能被当成新回复。迁移项目时建议先关闭 Cursor 来源，迁移完成后再开启。
