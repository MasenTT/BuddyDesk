# Windows：安全定位 WorkBuddy 会话

## 0.6.25 默认实例兼容路径

Windows 客户端仍没有公开的多实例直达接口。仅对已核验的 WorkBuddy 5.12.3 安装实现一条窄范围兼容路径：精确匹配默认自动发现的数据目录、唯一 WorkBuddy 主窗口和受核验的本地程序及应用包，校验会话属于该目录后，使用指定安装程序及配置目录请求打开已有会话。不承诺其他发行构建、升级版本、手动目录或多个实例可用。

请求发往 WorkBuddy 不等同于收到打开回执；BuddyDesk 不显示成功提示。无法安全定位时提供本地复制名称的方式，绝不跳到另一个实例。后文实例级回执契约仍适用于未来正式多实例适配。

## 0.6.24 现状

桥接边界、输入检查、实例身份、并发保护和回执逻辑均已在 Node 环境模拟测试。在 Windows 端，没有核验过能够向指定实例定位**现有**会话的传输通道，生产入口默认关闭。不能用系统默认协议处理程序代替实例路由，也不会擅自尝试打开其他实例或发送新任务。

[WorkBuddy Windows 安装指南](https://www.workbuddy.cn/docs/workbuddy/From-Beginner-to-Expert-Guide/Installation-Win-Guide) 和 [WorkBuddy 公开更新日志](https://www.workbuddy.cn/docs/workbuddy/Changelog) 未提供这种现有会话的实例级调用方式。[第三方应用分享接口](https://open.workbuddy.cn/docs/third-party-app) 面向分享和开始新任务，不等价于打开已有会话。[开放平台的 session/load](https://open.workbuddy.cn/docs/openapi) 用于加载其云端任务，也不是本地 Windows 客户端的跳转。macOS 的进程定向 Apple Event 也不是 Windows 传输。

## 接口契约

- 只从主进程调用 createRouter().open({sourceRoot, sessionId})；sourceRoot 必须由主进程根据已绑定的数据源解析，不接收页面传入的任意路径。
- 受信任的原生 adapter 才能接入。adapter.probe 必须在同一用户下核实活会话属于原始绑定的数据根、唯一进程拥有该**精确**数据根、进程的受信任 WorkBuddy 可执行文件及创建时间，以及只有此进程占有的点对点通道。不能用进程名、字符串命令行或系统默认 URL 处理器充当证明。
- adapter.openExact 应把会话解析和派送与探测得到的进程实例绑定，在派送时复核 PID、创建时间和端点所有权，并在收到 AbortSignal 后中止未派送的动作；不能重试到其他实例，也不要写入 WorkBuddy 私有数据或制造“已读”。受支持的目标进程需返回同一个路径、PID、创建时间、端点、请求 nonce 和会话 UUID，且明确确认打开了原会话。
- 生产 adapter 缺失、身份不明确、回执不符或超时，统一不显示成功，也不降级到系统全局跳转。模拟测试不访问 WorkBuddy。
