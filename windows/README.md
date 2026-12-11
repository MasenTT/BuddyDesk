# BuddyDesk Windows 0.6.25

独立的 Windows x64 便携版，不替换 macOS 版。Windows x64 云端 CI 已启动打包后的程序并运行合成数据；另在真实 Windows 已核对 WorkBuddy 会话积分和卡片布局；精准跳转及实时同步尚未做端到端验收。

## 使用

1. 将 BuddyDesk-Windows-0.6.25-x64.zip 完整解压，打开 BuddyDesk.exe；不要只移动 EXE。
2. 没有兼容目录时默认进入演示看板；也可以运行 BuddyDesk.exe --demo-only，强制整个进程不发现 WorkBuddy、不连接本机数据目录。
3. 正常模式的「设置 → WorkBuddy 数据目录」可以添加同时包含 workbuddy.db 和 projects 的目录。自动探测只检查用户目录与 AppData 中的有限候选位置，不扫描磁盘，不把未验证路径算成实例。可重命名，解除自定义绑定不会删除 WorkBuddy 文件。
4. 状态区的实例名称、数字和留白都可点击。看板卡片最大宽度 260 像素，多张并排，窄窗口自动换行。任务卡顶部是执行状态，底部是已核实的分组或工作目录，时间旁显示该会话本机记录的累计积分。没有记录显示「积分 —」，明确为零显示「积分 0」。定时叠卡展开后每次运行分别显示。角色单击尝试定位，双击打开角色选择；在同一已核实分组内选择会一起更新。
5. 系统托盘可打开看板、进设置、切换定时任务显示与主题、退出应用。关闭窗口时，有托盘就隐藏窗口；托盘不可用时正常退出。

## 验收边界

| 项目 | 已实现与模拟验收 | 边界 |
| --- | --- | --- |
| 实例与看板 | 多实例、状态统计、时间段与展开控制、浅深色、定时任务弹出、两个独立计数/显示开关 | Windows 不同 WorkBuddy 版本的实际目录与数据库兼容性未经真机验证 |
| 状态与已读 | 最新请求及终止证据、保守历史状态、原生未读和同版本的未读→已读观察、同组迁移与删除、只读和隔离 | 证据缺失时显示未知；读标记不会由 BuddyDesk 自行写入 |
| 数据更新 | 数据库和日志事件合并、后台进程缓存、元数据兜底；模拟日志追加到后台结果低于 1 秒 | 不是 Windows 真机从界面操作到看板的端到端延迟，也未测 Windows 性能 |
| 角色 | 144 个角色，四类各 36 个；组内同步、移动后跟随目标组、搜索别名、持续运行、已完成未读举手 | 角色选择只保存在 BuddyDesk 本地 |
| 托盘 | Windows 托盘实现与菜单行为模拟 | Windows 系统托盘可见性尚未在真机确认 |
| 精准跳转 | 依据目标目录、会话 UUID、进程身份和精确回执的安全校验与模拟通过 | 没有已核实的 WorkBuddy Windows 本地传输接口，正式连接默认禁用，不尝试打开未知实例；见 [路由说明](routing-notes.md) |

[WorkBuddy Windows 安装指南](https://www.workbuddy.cn/docs/workbuddy/From-Beginner-to-Expert-Guide/Installation-Win-Guide)说明客户端安装，但没有记录本地精准跳转协议。[WorkBuddy 第三方分享接口](https://open.workbuddy.cn/docs/third-party-app)不支持指定目标会话，不能代替精准跳转。界面不联网；SQLite 只查询临时副本，源日志只读。单次快照有体积和读取窗口上限，超限或写入繁忙不猜状态。

## 源码、测试与打包

使用 Node.js 24+ 安装开发依赖，运行 npm test 和 npm run test:ui。后者在模拟 DOM 中装载真实看板脚本，通过替身调用本地 IPC，不访问 WorkBuddy。使用 npm start 启动，需要已下载的平台 Electron。Windows 下可以用 PowerShell 执行 .\pack-windows.ps1 重建 x64 便携包，脚本下载固定 Electron 版本并验证 SHA-256。便携包不含 WorkBuddy 会话、数据库、日志或账号，不是签名安装程序。

此分支将角色素材存为 role-assets.zip。运行源码测试前需把它解压到 assets/（解压后存在 assets/roles/）。Windows 打包脚本会自动解压。GitHub Actions 测试只使用演示数据，不启动 WorkBuddy。


## 0.6.25 的直达范围

Windows 只对已核验的 WorkBuddy 5.12.3 默认单实例、匹配的已验证客户端构建启用会话直达。多实例、手动目录或其他版本保留「复制会话名称」，请在对应 WorkBuddy 实例搜索。托盘恢复通过自动事件回归，未完成 Windows 通知区图标的实机点验。