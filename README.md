# AgentDesk

> **AgentDesk** 是 BuddyDesk 的新名字。GitHub 仓库名和历史下载保持不变。查看[产品兼容说明](docs/AgentDesk.md)和[统一时间看板](docs/UnifiedTimeline.md)。

**AgentDesk is a local timeline for WorkBuddy, on-device Codex, and explicitly reported Dot tasks on macOS.** The new release is an Apple-silicon macOS preview; Windows remains on BuddyDesk v0.6.25.

AgentDesk 把 WorkBuddy 多实例、本机 Codex 和已获授权的 Dot 任务放在同一张时间看板。**Dot 默认未配对**，只接受本机程序主动送来的状态变化，不读取聊天正文、不轮询、不发心跳。ChatGPT 可手动添加会话链接或导入授权的元数据快照；**ChatGPT Work 仅有本机接收端，未接入账号**。未连接 OpenAI 私有会话或云端实时服务；安装 ChatGPT 客户端不会授予会话读取权限。

**0.7.6 macOS 预发布：**新增显式单任务 Dot 上报入口，修复终态卡片 72 小时到期后残留。支持[手动添加 ChatGPT 会话链接及配置 Work 本机主动上报](docs/ChatGPTOptIn.md)。未接通真实 Work 账号，也不会自动同步 ChatGPT 或 Dot 云端会话。仅更新 Apple 芯片 Mac，Windows 下载仍沿用 0.6.25。

## 和原生 WorkBuddy 有什么区别？

**WorkBuddy 用来执行任务，AgentDesk 用来看全局。** AgentDesk 是一个只读看板，不替代 WorkBuddy，也不运行、停止或修改任务。

| 场景 | 原生 WorkBuddy | AgentDesk |
| --- | --- | --- |
| 同时使用多个实例 | 在对应客户端中执行任务、查看对话原文 | 在同一时间看板看所有实例；卡片显示真实来源，可按实例过滤 |
| 快速找最近的任务 | 回到会话列表查找 | 按时间段展开，再按状态筛选；卡片优先显示分组 |
| 定时任务跑了很多次 | 打开任务会话查看运行内容 | 同一定时任务的多次运行可叠放，少占看板空间 |
| 想知道哪些结果还没看 | 在 WorkBuddy 打开并阅读 | 读取 WorkBuddy 的未读证据、显示提醒，不自行标记已读 |

只用一个实例、主要是执行和聊天的话，直接用 WorkBuddy 就够了。同时盯多个实例、多个定时任务时，AgentDesk 的价值最大。macOS 可从卡片定位到已核实的 WorkBuddy 实例；Windows 预览版暂不启用真实精准跳转。

## 下载

| 平台 | 已发布版本 | 下载 |
| --- | --- | --- |
| macOS（Apple 芯片，macOS 13+） | **AgentDesk 0.7.6 预发布** | [GitHub Release：App ZIP、SHA-256](https://github.com/MasenTT/BuddyDesk/releases/tag/v0.7.6) |
| Windows x64 | BuddyDesk 0.6.25，未变更 | [历史统一发布：EXE 安装包、便携 ZIP](https://github.com/MasenTT/BuddyDesk/releases/tag/v0.6.25) |

macOS ZIP 内含采用 ad-hoc 临时签名的应用，未做 Apple 公证；Windows 包维持旧版签名与验收口径。请先核对该版本随包发布的 SHA-256。旧版 macOS DMG 仍在 [0.6.25 统一发布](https://github.com/MasenTT/BuddyDesk/releases/tag/v0.6.25)。

**0.7.4 变更：**本机 Dot 状态上报、静默后的「待更新」、完成状态保留和重启恢复、撤销配对并清除上报记录。macOS 已用合成任务在真实原生窗口验证，不代表已经接通 Dot 或 ChatGPT Work 的云端。更多见[使用和授权边界](docs/DotTaskReports.md)与[更新日志](CHANGELOG.md)。

Windows 本次未发新包、未变更代码，也没有重新验收。其旧版验证范围见 [Windows 说明](windows/README.md)和[旧版验收报告](https://github.com/MasenTT/BuddyDesk/actions/runs/48357051724)。

历史下载：[0.6.23](https://github.com/MasenTT/BuddyDesk/releases/tag/v0.6.23) · [0.6.22](https://github.com/MasenTT/BuddyDesk/releases/tag/v0.6.22) · [macOS 0.6.22](https://github.com/MasenTT/BuddyDesk/releases/tag/v0.6.22-macos) · [Windows 0.2.0](https://github.com/MasenTT/BuddyDesk/releases/tag/v0.2.0-windows)。

## macOS 界面预览

![AgentDesk 新图标](Resources/Brand/AgentDesk-64.png)

以下截图来自 BuddyDesk 0.6.21，使用合成演示数据，不包含真实会话。

### 主看板 · 浅色

按实例和时间段浏览会话。卡片上的颜色表示任务状态，底部优先显示分组名称。

![BuddyDesk 浅色主看板，展示实例标签、状态筛选、时间分区和会话卡片](docs/screenshots/board-light.png)

### 主看板 · 深色

![BuddyDesk 深色主看板，展示相同的实例和会话布局](docs/screenshots/board-dark.png)

### 像素角色 · 已读与未读

已完成但未读时，角色举手提醒；读过后恢复普通完成姿势。

![像素小人、猫咪和巧克力角色的未读举手与已读姿势对照](docs/screenshots/completed-read-states.png)

## macOS 首次运行和多实例

1. 在本机安装并打开 WorkBuddy 至少一次。
2. 打开 AgentDesk：它先识别当前 macOS 用户的标准目录 `~/.workbuddy`，同时检查已知的 `~/.workbuddy-b`、`~/.workbuddy-c`。不扫描整台电脑。
3. 如果有自定义目录或更多实例，点齿轮进入「WorkBuddy 数据目录」，添加或配置实例，选择同时包含 `workbuddy.db` 和 `projects` 的目录。同一个数据目录不能重复绑定。
4. 这也是查找缺失目录、权限和格式问题的地方。没有可用目录时，先打开 WorkBuddy 或手动选择数据目录。

「显示定时任务」只管看板显示；「未读统计包含定时任务」只管未读合计，不修改卡片上的阅读标记。早期会话只在 WorkBuddy 有明确终态记录且能与最新一轮内容对应时补齐为历史状态；证据不足仍标为未知。

从 0.6.23 起，会话卡片在时间旁显示本机 WorkBuddy 记录的该会话累计积分。无记录显示「积分 —」，确有零消耗才显示「积分 0」。定时任务叠卡展开后按每次运行分别显示；每张卡片标明对应的 WorkBuddy 实例。该数字不代表账号余额，也不从 token 换算；账单明细以 [WorkBuddy 套餐与用量](https://www.workbuddy.cn/docs/workbuddy/Usage)为准。

会话卡片优先显示 WorkBuddy 分组；悬停可看工作目录。没有可核实的分组名称时，卡片显示工作目录。

AgentDesk 不修改 WorkBuddy 数据。点击会话，只向身份已核验的对应 WorkBuddy 进程定位；没有足够证据时不使用其他实例代替。首次跳转可能需要 macOS 的自动化授权。

## macOS 构建与测试

Apple 芯片 Mac、macOS 13+，安装 Xcode Command Line Tools。不需要第三方依赖；测试及一次性任务发布器使用命令行工具附带的 Python 3。

```sh
./scripts/build.sh
open dist/AgentDesk.app
./scripts/test.sh
```

构建脚本输出本机签名、未公证的应用。全量回归使用合成数据与临时数据库，不修改实际 WorkBuddy 目录，不访问 OpenAI 云端。

## 工程结构

- `Sources/AgentDesk/main.swift`：看板、数据读取、实例设置、定位和回归入口。
- `Resources/`：应用图标、清单与像素角色。人物、动物、水果、食物各 36 个，共 144 个角色。
- `scripts/`：macOS 构建与测试。
- [`windows/`](windows/)：Windows 预览版、安装包脚本和模拟测试。
- [像素角色生成器](tools/pixel-characters/README.md)及[资源规范](docs/PixelCharacters-v1.md)。

仓库不含真实会话、数据库、日志、账号、用户偏好或发行安装包。
