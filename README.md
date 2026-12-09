# BuddyDesk

BuddyDesk 是 Apple 芯片 Mac 上的 WorkBuddy 会话看板。会话按实例和时间段展示；同一定时任务的运行可以叠放。状态、未读和分组从各自的数据源读取。

当前版本：**0.6.21**。

## 界面预览

以下截图来自 BuddyDesk 0.6.21，使用合成演示数据，不包含真实会话。

### 主看板 · 浅色

按实例和时间段浏览会话。卡片上的颜色表示任务状态，底部优先显示分组名称。

![BuddyDesk 浅色主看板，展示实例标签、状态筛选、时间分区和会话卡片](docs/screenshots/board-light.png)

### 主看板 · 深色

![BuddyDesk 深色主看板，展示相同的实例和会话布局](docs/screenshots/board-dark.png)

### 像素角色 · 已读与未读

已完成但未读时，角色举手提醒；读过后恢复普通完成姿势。

![像素小人、猫咪和巧克力角色的未读举手与已读姿势对照](docs/screenshots/completed-read-states.png)

## 首次运行和多实例

1. 在本机安装并打开 WorkBuddy 至少一次。
2. 打开 BuddyDesk：它先识别当前 macOS 用户的标准目录 `~/.workbuddy`，同时检查已知的 `~/.workbuddy-b`、`~/.workbuddy-c`。不扫描整台电脑。
3. 如果有自定义目录或更多实例，点齿轮进入「WorkBuddy 数据目录」，添加或配置实例，选择同时包含 `workbuddy.db` 和 `projects` 的目录。同一个数据目录不能重复绑定。
4. 这也是查找缺失目录、权限和格式问题的地方。没有可用目录时，先打开 WorkBuddy 或手动选择数据目录。

「显示定时任务」只管看板显示；「未读统计包含定时任务」只管未读合计，不修改卡片上的阅读标记。早期会话只在 WorkBuddy 有明确终态记录且能与最新一轮内容对应时补齐为历史状态；证据不足仍标为未知。

会话卡片优先显示 WorkBuddy 分组；悬停可看工作目录。没有可核实的分组名称时，卡片显示工作目录。

BuddyDesk 不修改 WorkBuddy 数据。点击会话，只向身份已核验的对应 WorkBuddy 进程定位；没有足够证据时不使用其他实例代替。首次跳转可能需要 macOS 的自动化授权。

## 构建与测试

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
- `scripts/`：构建与测试。
- [像素角色生成器](tools/pixel-characters/README.md)及[资源规范](docs/PixelCharacters-v1.md)。

仓库不含真实会话、数据库、日志、账号、用户偏好或发行安装包。
