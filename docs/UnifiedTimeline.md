# AgentDesk · 统一时间看板

**不用切换页签。** WorkBuddy 的各实例、Codex、ChatGPT 和 Dot 的会话统一按时间混排（普通会话用更新时间，定时运行用本次执行时间）；每个非空小时一横行，可以横向查看同小时剩下的会话。0–1、1–3、3–5、5–12 小时仍默认展开。卡片上显示来源，只有真实存在的 WorkBuddy 实例显示实例名；Codex 只标本机，ChatGPT 和 Dot 不虚构实例。

默认「全部来源」。如需聚焦，左上范围可按平台或具体 WorkBuddy 实例筛选。重复记录只在**同来源、同账户或 WorkBuddy 实例、同会话 ID**时合并；标题一样不合并。重复定时执行只在相同 WorkBuddy 实例、相同小时内叠放；跨小时或跨实例保持独立。原状态、未读证据、积分、角色和精确跳转路径保留。

右上「数据来源」展示独立的连接状态与接入设置；未接入来源不生成假卡片。齿轮仍有 WorkBuddy 数据目录和原显示设置。

## 像素角色

WorkBuddy 延续原分组角色与双击选择；其他来源按可核实的任务状态显示角色，不按名称或是否打开客户端猜测工作状态。可确认运行时侧身循环打字，结束时使用单次动作；阅读状态未知就显示中性角色。已完成的已读/未读动作只来自确凿阅读信号。关闭「快速设置 → 会话角色动效」仍可看到静态角色；macOS 的「减少动态效果」优先。

## 接入状态和边界

检测到本机 ChatGPT App 只证明客户端存在，不表示已获得私人会话或 Dot 任务的读取权限；Dot 是 ChatGPT 中可用的工作视图，还是依赖云端状态。

- **Codex**：仍只读本机、可核实归属的会话索引。显示已观察到的状态，不代表全账户云端以及全部长时间运行任务。未核实跳转送达时，不把发出链接称为完成 end-to-end 验收。
- **ChatGPT / Dot 导入快照**：与 0.7.0 兼容，独立标「快照」，不是实时状态。
- **ChatGPT 本机快照推送**：右上数据来源 → ChatGPT → 「启用本机推送」。接收端不会把自行启动误写成某来源已接入。只有收到已配对本机程序的有效事件，才标「本机推送」。30 秒无新事件就标断开并隐藏旧卡，恢复推送即自动重连。不主动访问联网服务。用户可以从设置查看配对文件位置，或直接断开、撤销配对。
- **Dot 本机任务上报**独立于快照推送，见 [使用和授权边界](DotTaskReports.md)。
- **OpenAI 上游尚未接入**。不能用 ChatGPT 登录、API Conversations 或 API webhooks 顶替私人 ChatGPT / Dot 会话订阅。[Sign in with ChatGPT](https://developers.openai.com/cookbook/articles/sign-in-with-chatgpt) 的身份和用量授权不授予 ChatGPT 会话访问；[导出聊天记录](https://help.openai.com/en/articles/7260999-exporting-your-chatgpt-history-and-data) 不是实时数据。[MCP Events](https://developers.openai.com/plugins/build/mcp-events) 是三方插件向 ChatGPT 报告其自己的事件，不是 ChatGPT 把用户会话事件发给插件。AgentDesk 不使用 Cookie、WebStorage、私有 HTTP 接口、共享会话内容或重新登录的变通方式。

## 历史 ChatGPT 本机快照推送协议（v1）

0.7.5 提供[手动链接与 Work 专用事件](ChatGPTOptIn.md)；继续接受手动导入的 v1 快照，不会把 0.7.4 的 v1 接收权限静默切换成 Work 配对。

这部分不是给所有人开启的外部网络服务。默认关闭，需要用户明确启用。Dot 0.7.4 改用独立的[任务上报协议](DotTaskReports.md)，不接受 v1 快照推送。采用 macOS Unix 域套接字（没有监听 TCP）；校验进程本机 UID、来源独立凭证和固定账户范围。只有本机同一用户可读取配对目录中的专用配置。未验证官方账户；授权上游程序须在**自身**确认是当前用户/工作区且允许下放元数据。

1. 通过设置中的「在 Finder 中显示配对配置」找到本机文件。每个来源一个 JSON，权限 0600，父连接目录 0700；包含版本、产品、Unix socket 路径和 32 字节专用密钥。密钥不是 OpenAI 账户令牌，不得放进日志、命令参数、同步盘或 Git。
2. 仅将**授权来源的最新全量小快照**送入套接字。负载最多 512 KiB，内层仍是 [快照规格](ConversationSources.md#快照格式-v1供已授权的私有元数据导出器使用) 的严格字段；新增 `accountScope`（该账户的稳定 64 个小写十六进制字符的本地标识，禁止放邮箱、用户姓名或明文账户 ID）和 `sequence`（正整数，以当次凭证为单位严格递增）。
3. 保存字段 `version`: 1，`source` 是 `ChatGPT`，`syncedAtMs` 取真实取样时刻；`sessions` 白名单为 `id`、`title`、`updatedAtMs`、有证据才带 `status` 及 `statusAtMs`。禁止原文、预览、Cookie、自定义 URL。发送时，快照年龄应在 20 秒以内。不能用脚本改写静态快照的时间来冒充实时成功。
4. 消息体为 UTF-8 JSON 原始字节，帧格式 `BUDDYDESK/1 <HMAC-SHA256 的 64 位小写 hex>\n<JSON>`。HMAC 对原始 JSON 字节计算。写完调用 `shutdown(SHUT_WR)`，仅返回 `ok\n` 或 `rejected\n`。不把标题、会话 ID 或口令放入运行日志。
5. 第一次通过认证的连接绑定该来源的本机账户范围；应用重启会轮换密钥而保留用户的授权和范围约束。主动断开会撤销凭证、清除连接并解除范围绑定。旧连接静默 30 秒就会失活；真正新的消息到达后自动恢复。如有持续工作中的会话，发布器需要提供新的可验证状态，不能以时间或进程存在作为证据。
6. 收到的实时元数据只在进程内存中保存。手动导入的快照仍按旧 `Feeds` 规则，本机仅 0600，不与实时来源混并为同一连接。

### 开发侧的推送工具

`scripts/push-gpt-metadata.py` 将发布器已获授权的元数据批次转发给当前 Mac 上的 AgentDesk。它不负责从 OpenAI 拉取数据、没有后台行为，不会要求输入 OpenAI 令牌。生产者自行持有产品各自的稳定伪名账户范围、合法状态和严格递增序列；工具不伪造任何这些字段。**不提供读取实际历史或聊天正文的上游抓取器。**

```sh
./scripts/push-gpt-metadata.py --source ChatGPT --metadata /path/to/private-authorized-event.json
```

## 回归与验收

```sh
./scripts/test.sh
dist/AgentDesk.app/Contents/MacOS/AgentDesk --conversation-probe
dist/AgentDesk.app/Contents/MacOS/AgentDesk --render-conversations dist/preview
```

`--bridge-test --bridge-real-expiry` 在隔离目录用合成的 v1 发布器验证旧协议的真实 Unix socket 的接收、运行/待处理→终态、过期、断开及重连、来源和账户隔离、撤权和键值轮换。以实际经过的 30 秒验过期。它没有连接 OpenAI 的真实聊天，也不以这种结果替代云端端到端验收。


当前 Dot 任务上报的持久化、权限边界及实际过期验证由 --dot-events-test --dot-real-expiry 覆盖。
