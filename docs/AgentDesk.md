# AgentDesk · 本机改名与兼容

**AgentDesk** 是原 BuddyDesk 的新名字。从 **macOS 0.7.2** 起，窗口、菜单、程序包、可执行文件和图标统一改为 AgentDesk。统一时间看板的分组、过滤、数据接入设置和 WorkBuddy 跳转不变。

## 工程与安装包

- Mac 源码在 Sources/AgentDesk/。构建后的包是 AgentDesk.app，不需要固定工程路径。
- 之前的 Windows 0.6.25 仍名 BuddyDesk；GitHub 仓库名、历史标签和下载地址保持不变。

## 数据与回退

- 不迁移已有偏好、WorkBuddy 数据目录和已读记录。内部 Bundle ID 保持 `local.buddydesk.board`，既有设置键也不变。
- 私有元数据还是原本的 `~/Library/Application Support/BuddyDesk`。其下 `Feeds/` 与 `Bridge/` 保持原路径；已配置的本机发布器可以继续使用 `BUDDYDESK/1` 协议。旧目录名是为了兼容，**不需要另建或重命名**。
- 产品自身显示名变更不等于 WorkBuddy／Codex 客户端或账号变更。若系统重新询问 WorkBuddy 自动化权限，按需从 macOS 设置授权；不关闭系统保护。
- 手工升级前保留原应用副本。需回退时，先退出 AgentDesk，再使用之前保留的 `Previous-BuddyDesk.app`，不要同时运行两个使用同一设置域的版本。

## 图标来源

三条横向会话轨迹用一条纵向时间轴相连，分别采用冰白、青绿和淡紫；底色低对比、圆角，简洁区分“看全局”与单个助手。菜单栏用同一符号的 17 点单色模板，不强制指定浅色或深色。

- 应用图标：`Resources/AgentDesk.icns`；矢量源和 PNG 预览在 `Resources/Brand/`。
- 可复现渲染：`tools/branding/render-agentdesk.swift`。正常构建使用仓库中已有的图标文件，不增加额外依赖。
