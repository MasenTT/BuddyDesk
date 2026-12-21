# ChatGPT 接入：手动私有链接与本机 Work 事件

AgentDesk 0.7.5 macOS 预发布版把两种接入明确分开。两者都不读取 ChatGPT 账号历史、网页正文、登录凭证和已读信息，也没有对外监听服务。

## 普通 ChatGPT 会话

在「数据来源 → ChatGPT → 添加或管理会话链接」粘贴或拖入浏览器地址栏的标准私有会话 URL，再按「添加链接」。接受格式严格为 **https://chatgpt.com/c/<UUID>**。只保存 UUID、本机自定别名、加入时间；重复同一 UUID 不覆盖名称或重复添加。拒绝分享地址、代理或落地页、重定向参数、非 HTTPS、自定义端口或藏有凭据的链接。

卡片按**加入时间**进入同一时间轴，状态始终未知。点开时交给系统默认浏览器，利用浏览器原有的登录；如果当前账号无权访问，AgentDesk 不绕过权限。移除只删除本机链接，不影响原 ChatGPT 会话。应用不会自动读取剪贴板。

## ChatGPT Work 主动上报

「数据来源 → ChatGPT → 启用 ChatGPT Work 任务上报」只会启用 **本机接收端**。不同于 Dot，配对文件为 chatgpt-work.json，监听独立 Unix socket，撤销可清除 Work 已上报记录，但不影响手动链接或 Dot。新安装默认未配对。旧快照可手动导入，但旧快照的接收配置不自动升级为 Work 配对。

**真实 Work 依然需要一个受支持、且明确有本机任务执行权限的 Work 流程主动发送。** 单纯安装或登录客户端、开启 AgentDesk 接收端，都不能让 AgentDesk 读取原有聊天或知道任意 Work 任务状态。这版完整测试只覆盖签名本机接收链与合成任务，未证明任何实际 Work 账号已接入。可参考[官方本机访问要求](https://learn.chatgpt.com/docs/enterprise/cloud-local-access)。

发布器是应用内的 report-chatgpt-work-task.py，随 Mac 软件打包。输入采用 [Dot 任务上报](DotTaskReports.md) 的 v2 最小字段，**source 必须是 ChatGPT Work**；scope 必须由授权者按产品独立生成，不能复用 Dot 的配对凭据。eventId 和 taskId 是随机本机识别符，不是 ChatGPT 会话 URL 中的识别符。只应传用户同意的本机别名和已证实的状态；未知状态、缺少授权或本机离线时不重试、不伪造状态。

正式来源处提交状态变化时，可用下列异步方式返回，不等待实际发布成功（无需开启定时任务或常驻进程）：

    /usr/bin/python3 "$HOME/Applications/AgentDesk.app/Contents/Resources/report-chatgpt-work-task.py" --metadata /path/to/private-event.json --background

提交方负责生成和清理所拥有的 0600 文件。没有心跳，活跃状态超过 30 秒显示「待更新」；已确认终态最多展示 72 小时。原始发布器只在本机执行，单次后台等待预算 500 毫秒，不重试。不要将配对文件或临时事件提交到仓库，也不要在尚未取得授权时启用。
