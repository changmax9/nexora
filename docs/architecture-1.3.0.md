# Nexora 1.3.0 架构与升级验证

适用于 macOS 客户端，从 1.2.2 升级。默认构建号由 1020002 升至 1030000。应用仍使用 SwiftUI、AppKit、Mihomo、独立 TUN helper 和 Sparkle。最低系统版本保持 macOS 15。

## 哪些操作可以改变连接

| 入口 | 可以做什么 | 失败时的行为 |
| --- | --- | --- |
| 菜单栏显示与隐藏 | 读缓存，已有内核时查询节点 | 忽略已取消或过期的响应，保留进程、代理和已确认模式 |
| 离线浏览节点、测速、选择节点 | 按需启动普通控制器，派生配置关闭 TUN 和自动路由 | 不向 helper 申请权限，不自动启用系统代理 |
| 显式连接与已连接时切换 TUN | 新连接默认开启系统代理并回读验证。TUN 按独立选择启用。会话内关闭系统代理后，切换 TUN、重启内核和更换档案保留关闭状态 | 停止失败的候选，尝试恢复原会话，保留错误 |
| 修改节点、规则或当前档案 | 校验候选，应用并回读，最后写入选择 | 恢复原档案或规则。关闭旧连接失败时保留已确认的节点 |
| 健康检查、唤醒、网络变化 | 按连续失败次数、恢复冷却时间和网络服务身份决定是否恢复 | 连续故障时优先恢复系统代理。恢复未确认时保留记录，允许重试 |
| 正常退出 | 等待切换队列、恢复系统代理、停止内核，再答复 AppKit | 仍需清理时取消退出，保留重试入口 |

断开时，系统代理开关显示“启动时自动开启”，待连接并确认生效后可手动关闭。若旧设置仍待恢复，开关保留恢复入口。离线时可以单独预选 TUN。只启动内核、查看节点和测速都不会接管系统代理。

## 代码入口

- [NexoraRuntime](../Sources/NexoraRuntime/RuntimeSnapshot.swift) 定义运行快照、控制器类型、待生效偏好、已确认值和重启策略。[节点选择策略](../Sources/NexoraRuntime/ProxySelection.swift) 负责选择组关系。此目标不依赖 SwiftUI、AppKit 或网络服务。
- [RuntimeCoordinator](../Sources/ClashGlassCore/Stores/RuntimeCoordinator.swift) 维护启动屏障和串行切换队列。主窗口、菜单栏和快捷指令通过 [AppStore](../Sources/ClashGlassCore/Stores/AppStore.swift) 共享实例。切换期间的异步读请求使用会话和请求版本检查。
- [运行控制](../Sources/ClashGlassCore/Stores/AppStore+Runtime.swift)、[健康监测](../Sources/ClashGlassCore/Stores/AppStore+Monitoring.swift)、[节点与测速](../Sources/ClashGlassCore/Stores/AppStore+Proxies.swift)、[档案](../Sources/ClashGlassCore/Stores/AppStore+Profiles.swift)和[分流](../Sources/ClashGlassCore/Stores/AppStore+Routing.swift) 分别实现对应动作。分流在控制器运行时检查规则前缀和实际目标，热重载还要恢复并核对运行模式。
- [ConfigurationService](../Sources/ClashGlassCore/Services/ConfigurationService.swift) 在独立 actor 处理启动配置、候选配置和回滚。原始订阅、派生 YAML 和提交给 helper 的数据分开处理。helper 保留独立校验。
- [SystemProxyCoordinator](../Sources/ClashGlassCore/Services/SystemProxyCoordinator.swift) 在专用队列中按网络服务采集、保存、写入、回读和恢复。恢复保留第三方更改，并兼容早期缺少端口信息的记录。
- [TelemetryStore](../Sources/ClashGlassCore/Stores/TelemetryStore.swift)、[ConnectionListStore](../Sources/ClashGlassCore/Stores/ConnectionListStore.swift)、[DiagnosticsStore](../Sources/ClashGlassCore/Stores/DiagnosticsStore.swift)、[SubscriptionStore](../Sources/ClashGlassCore/Stores/SubscriptionStore.swift) 和 [AnnouncementStore](../Sources/ClashGlassCore/Stores/AnnouncementStore.swift) 分别管理页面状态和任务。内核校验与连接归属查询共用 [BoundedProcess](../Sources/ClashGlassCore/Services/BoundedProcess.swift)，限制执行时间与保留输出。

## 1.2.2 升级矩阵

| 项目 | 自动验证 | 仍需现场验证 |
| --- | --- | --- |
| 档案、订阅、节点、分流、外观偏好 | 用旧版 JSON、临时偏好和原始 YAML 核对原路径、ID、内容和读取前后字节 | 有实际订阅的长时间运行和跨设备迁移 |
| 系统代理及旧恢复记录 | 模拟服务改名、迁移、写入无效、恢复失败、其他进程拥有记录和第三方代理变更 | Wi-Fi 与有线切换、睡眠唤醒、系统权限确认 |
| 普通内核和 TUN | 打包内核校验两种派生配置，普通控制器在回环地址执行热重载，模拟 helper 的拒绝、失败与重试 | 已安装的签名 helper 真实授权、路由与 DNS 接管及恢复 |
| 应用、更新和快捷指令 | 比较包标识、版本号、更新源与公钥，检查嵌套签名、资源以及五个 App Intent 标识 | 真正的 Sparkle 更新、Siri 调用和其他 macOS 版本上的安装 |
| 连接页与菜单栏 | 隔离窗口验证 Start、代理开关、TUN、模式选择、搜索和分组，模拟面板取消和控制器异常 | 不同显示器、辅助功能和真实大流量场景 |

## 本地验证

在仓库根目录执行下列命令。后两行使用现有独立候选包，测试仅使用虚构配置和回环地址。真实系统网络测试由另外的环境变量控制。

```bash
swift build
swift build -c release
swift test
./script/test_mihomo_installer.sh
./script/test_announce.sh
NEXORA_PRESENTATION_TESTS=1 NEXORA_OFFLINE_CORE="$PWD/dist/1.3.0/Nexora.app/Contents/Resources/mihomo" swift test --filter 'dashboardStartAndSwitches|connectionsPageRefreshes|clearGlassKeepsSearch|hoveringAnUnselectedChoice|bundledCoreAcceptsPreview|isolatedLoopbackController'
python3 script/verify_bundle.py --app dist/1.3.0/Nexora.app --version 1.3.0 --build 1030000 --dmg dist/1.3.0/Nexora-1.3.0.dmg --verify-manifest dist/1.3.0/Nexora-1.3.0.manifest.json
```

## 打包和发布

在本地运行 `NEXORA_DIST_DIR="$PWD/dist/1.3.0" CODE_SIGN_IDENTITY="Apple Development: …" ./script/package_release.sh 1.3.0 --local` 会生成独立的测试包，关闭自动更新检查。将身份占位符替换为本机签名身份。打包前记录提交、构建输入、依赖锁和内核补丁。签名完成后记录包内文件、Geo 数据和 DMG 的 SHA-256。

正式发布使用 [README 的发布流程](../README.md#publish-an-update)。从干净的版本提交构建 `--community` 候选，上传同一次构建的 DMG 和清单到对应标签的草稿。工作流核对只读挂载的文件、来源和摘要后再签署更新信息。清单用于发现来源或文件不一致，不能替代代码签名、公证或真机升级验证。
