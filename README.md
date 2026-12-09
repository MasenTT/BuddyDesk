# BuddyDesk

适用于 Apple Silicon Mac 的 WorkBuddy 会话看板。它在本机按实例 A / B / C 查看会话，按时间和执行状态筛选，聚合同一定时任务的多次运行，并定位到对应的 WorkBuddy 会话。

当前正式版：**0.6.1**。读取 WorkBuddy 的本地未读标记，确认同一版内容的未读清除后才显示「已读」。后台自动同步，界面没有手动刷新按钮或转圈。本仓库不包含真实会话、数据库、日志、账号或安装包。尚在确认中的阅读样式和定时任务计数开关没有合入。

## 构建和运行

需要 Apple Silicon、macOS 13 或更新版本，以及 Xcode Command Line Tools。无需第三方依赖。

```sh
./scripts/build.sh
open dist/BuddyDesk.app
```

运行本地测试（只使用合成数据，不写入真实 WorkBuddy 记录）：

```sh
./scripts/test.sh
```

## 工程结构

- `Sources/BuddyDesk/main.swift`：界面、本地状态读取、实例定位、测试入口。
- `Resources/`：macOS 应用清单及应用图标。
- `scripts/`：构建与测试脚本。

BuddyDesk 仅读取 WorkBuddy 本地文件和会话标记，不修改其数据库。跳转只向已核验的对应实例发出定位请求。首次使用跳转时，macOS 可能要求授权 Apple Events。对无法确认的执行或阅读状态，不做猜测。
