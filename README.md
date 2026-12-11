# BuddyDesk

BuddyDesk 是 WorkBuddy 的本地会话看板。按实例和时间段查看会话、执行状态及未读；同一定时任务的多次运行可以叠放。应用不上传 WorkBuddy 数据，也不将会话标为已读。

## 和原生 WorkBuddy 有什么区别？

**WorkBuddy 用来执行任务，BuddyDesk 用来看全局。** BuddyDesk 是一个只读看板，不替代 WorkBuddy，也不运行、停止或修改任务。

| 场景 | 原生 WorkBuddy | BuddyDesk |
| --- | --- | --- |
| 同时使用多个实例 | 在对应客户端中执行任务、查看对话原文 | 在同一看板切换实例，各标签显示运行中、已完成、待处理数量 |
| 快速找最近的任务 | 回到会话列表查找 | 按时间段展开，再按状态筛选；卡片优先显示分组 |
| 定时任务跑了很多次 | 打开任务会话查看运行内容 | 同一定时任务的多次运行可叠放，少占看板空间 |
| 想知道哪些结果还没看 | 在 WorkBuddy 打开并阅读 | 读取 WorkBuddy 的未读证据、显示提醒，不自行标记已读 |

只用一个实例、主要是执行和聊天的话，直接用 WorkBuddy 就够了。同时盯多个实例、多个定时任务时，BuddyDesk 的价值最大。macOS 可从卡片定位到已核实的 WorkBuddy 实例；Windows 预览版暂不启用真实精准跳转。

## 下载

[统一下载：BuddyDesk v0.6.25](https://github.com/MasenTT/BuddyDesk/releases/tag/v0.6.25)。同一发布页按平台选择文件。会话积分等变更见[更新日志](CHANGELOG.md)。

| 平台 | 已发布版本 | 安装包 |
| --- | --- | --- |
| macOS（Apple 芯片，macOS 13+） | 0.6.25 | DMG |
| Windows x64 | 0.6.25 预览 | EXE 安装包、便携 ZIP |

macOS 使用临时签名，未做 Apple 公证；Windows 安装包未作代码签名，两者都不是商店发布版。各版本的 SHA-256 校验文件随包提供。

Windows 版已在 GitHub Actions 的 Windows x64 环境通过 36 项合成测试、便携包启动以及安装包的安装、启动、卸载检查。已在真实 Windows 上只读核对会话积分和卡片布局；精准跳转默认关闭，真实已读同步及一秒内更新未验收。见 [Windows 说明](windows/README.md)和[验收报告](https://github.com/MasenTT/BuddyDesk/actions/runs/48357051724)。

旧下载仍有效：[0.6.23 统一发布](https://github.com/MasenTT/BuddyDesk/releases/tag/v0.6.23) · [0.6.22 统一发布](https://github.com/MasenTT/BuddyDesk/releases/tag/v0.6.22) · [macOS 0.6.22 历史发布](https://github.com/MasenTT/BuddyDesk/releases/tag/v0.6.22-macos) · [Windows 0.2.0 历史发布](https://github.com/MasenTT/BuddyDesk/releases/tag/v0.2.0-windows)。

## macOS 界面预览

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
2. 打开 BuddyDesk：它先识别当前 macOS 用户的标准目录 `~/.workbuddy`，同时检查已知的 `~/.workbuddy-b`、`~/.workbuddy-c`。不扫描整台电脑。
3. 如果有自定义目录或更多实例，点齿轮进入「WorkBuddy 数据目录」，添加或配置实例，选择同时包含 `workbuddy.db` 和 `projects` 的目录。同一个数据目录不能重复绑定。
4. 这也是查找缺失目录、权限和格式问题的地方。没有可用目录时，先打开 WorkBuddy 或手动选择数据目录。

「显示定时任务」只管看板显示；「未读统计包含定时任务」只管未读合计，不修改卡片上的阅读标记。早期会话只在 WorkBuddy 有明确终态记录且能与最新一轮内容对应时补齐为历史状态；证据不足仍标为未知。

从 0.6.23 起，会话卡片在时间旁显示本机 WorkBuddy 记录的该会话累计积分。无记录显示「积分 —」，确有零消耗才显示「积分 0」。定时任务叠卡展开后按每次运行分别显示；顶部实例标签不变。该数字不代表账号余额，也不从 token 换算；账单明细以 [WorkBuddy 套餐与用量](https://www.workbuddy.cn/docs/workbuddy/Usage)为准。

会话卡片优先显示 WorkBuddy 分组；悬停可看工作目录。没有可核实的分组名称时，卡片显示工作目录。

BuddyDesk 不修改 WorkBuddy 数据。点击会话，只向身份已核验的对应 WorkBuddy 进程定位；没有足够证据时不使用其他实例代替。首次跳转可能需要 macOS 的自动化授权。

## macOS 构建与测试

Apple 芯片 Mac、macOS 13+，安装 Xcode Command Line Tools。不需要第三方依赖。

```sh
./scripts/build.sh
open dist/BuddyDesk.app
./scripts/test.sh
```

构建脚本输出本机测试用的临时签名应用，不是已公证的对外安装包。测试使用合成会话与临时数据库，不修改实际 WorkBuddy 目录。

## 工程结构

- `Sources/BuddyDesk/main.swift`：看板、数据读取、实例设置、定位和回归入口。
- `Resources/`：应用图标、清单与像素角色。人物、动物、水果、食物各 36 个，共 144 个角色。
- `scripts/`：macOS 构建与测试。
- [`windows/`](windows/)：Windows 预览版、安装包脚本和模拟测试。
- [像素角色生成器](tools/pixel-characters/README.md)及[资源规范](docs/PixelCharacters-v1.md)。

仓库不含真实会话、数据库、日志、账号、用户偏好或发行安装包。
