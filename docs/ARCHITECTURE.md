# 架构

- `NativeSpaceMover`：WindowManager 拒绝私有移窗后使用原生拖拽；先验证命中元素属于目标窗口且不是按钮/标签/输入框，再验证窗口确实跟随拖动。桌面切换使用系统已有键位，跨屏先落到目标屏幕当前桌面；成功后校验窗口归属并恢复原桌面和鼠标。鼠标按下/释放由 `NativeWindowDrag` 配对管理，取消和失败也清理。顶部跨屏落点会触发系统覆盖层，因此使用目标工作区中央落点。

- `YabaibyeCore`：纯编号路由、物理键位映射、等权多叉分区树、落点区域与方向邻居选择。默认近方阵，三窗口为左侧上下、右侧满高的等宽两列，四窗口为 2×2；删去源窗口后折叠空组，同轴分区合并，从而形成等宽行列。
- `DragTiling`：30Hz 观察鼠标左键状态及 AX 窗口位移；只有真实移动窗口时显示 `DropOverlay`，松手后提交布局。尺寸变化视为调整大小，不触发分割。只处理同一 Space 的平铺窗口；暂停、权限撤销、Space 切换、窗口消失时清理蒙版。
- `DropOverlay`：不激活、不接收鼠标的 NSPanel，低饱和红色半透明底和斜向虚线；按 AX 顶部原点转为 AppKit 坐标。
- `DragPractice`：三个隔离的原生测试窗口，使用相同管理器与拖拽流程，关闭任意一个就结束练习并恢复原来的管理状态。
- `SpaceBridge`：Objective-C 桥接，动态解析 SkyLight / AX 窗口 ID，私有符号缺失时返回不可用，不因静态链接失败而崩溃。
- `SpaceRouter.navigationDisplay`：以焦点窗口屏幕 UUID（无焦点窗口时由 `NSScreen.main` 回退）忽略大小写定位当前显示器；另一屏幕取列表下一项并回绕，单屏或未知当前 UUID 不猜目标。`Command.cycle` 保留 `secondary` 序列化字段以兼容用户快捷键。
- `Spaces`：Space 快照、当前屏幕的系统左右桌面快捷键、Mission Control AX 导航、可验证的 WindowManager 桥接移窗。另一屏幕导航强制 Mission Control 定点选择并恢复原窗口焦点，避免系统 Control + 方向键切错屏幕。macOS 27 的 `mc.display` 位于 WindowManager 根节点，旧版位于 Dock 的 `mc` 容器。包括超时、取消和指针恢复。
- `Windows`：AX 标准窗口枚举，以 CG 可见列表 + 单 Space 归属过滤，排除桌面、弹窗、全屏和共享窗口。
- `WindowManager`：主线程串行操作，0.8 秒轮询可见窗口；仅对策略中的平铺成员协调布局，普通模式下新增浮动窗口不触发重排。布局成员或工作区改变时重排，Space 操作期间暂停布局更新与新快捷键命令。
- `StageTiling`：读取 `com.apple.WindowManager` 的 `GloballyEnabled`。侧栏缩略图可能沿用原窗口 ID，先排除和系统预览同位置同尺寸的记录，再比较 CG 渲染尺寸与 AX 原尺寸。这是依赖系统行为的启发式判断。每个显示器的当前 Space 按可管理窗口数决定单窗左侧预留，只有平铺成员参与分区。模式切换使已应用布局失效。每个 Space 在内存中按平铺成员集合保留最近 32 个分区，普通分区树单独持久化，工作区记忆仍按 Space 恢复。
- `WindowTilingPolicy`：记录本登录会话的显式平铺成员，未知窗口默认浮动。首次建立基线通过 `Windows.existingWindowIDs()` 纳入已有窗口，含其他 Space 和最小化窗口；之后仅显式切换修改成员，暂时不可见不删除归属。停止 / 重启管理保留策略，新登录会话重新建立基线；WorkspaceMemory 恢复稳定窗口记录后，覆盖对应成员状态，并恢复 `originalFrames`。
- `Hotkeys`：Carbon `RegisterEventHotKey`，不是全局键盘录制；注册任一键失败便整体撤销。
- `AppDelegate`：菜单栏、授权入口、登录项、诊断与首次使用说明。
- `SmokeTest`：用户主动运行的真实窗口/Space 集成测试，恢复桌面且保留独立的 SIP 验收要求。

窗口管理权限为辅助功能；不读取窗口内容，不持久化明文窗口标题或文档路径。更新检查仅向固定 GitHub 仓库及附件主机发送版本下载请求，不上传窗口数据。标准 macOS 登录项通过 `SMAppService` 管理。

当前阶段不包含：任意分区比例配置、无法唯一识别的多窗口恢复、Space 自动创建/删除、窗口透明度、动画关闭、焦点跟随鼠标。

窗口帧调整会临时关闭目标进程的 AXEnhancedUserInterface（仅当原来开启时），在结束/取消时恢复；这是避免辅助功能动画干扰几何更新的兼容处理。尺寸、位置、尺寸分阶段提交并等待稳定后读取实际值验证。

- `LayoutSpacing`：两个独立的 0–100 pt 偏好，UserDefaults 保存并校验；布局签名包含留白，因此忙碌时延迟的修改会在下次刷新应用。
- `SpacingSettings`：原生滑块/数值输入与缩放预览；不另存一份布局状态。
- `ForegroundPolicy` / `ForegroundKeeper`：按前后顺序与几何重叠判断普通后台窗口遮挡；只 Raise 当前前台焦点窗口，重新检查前台 PID 与焦点窗口 ID 后执行。AX Raise 返回成功也必须等待后续层级快照确认无遮挡，同一遮挡最多退避尝试 4 次；焦点、几何或遮挡变化后重新判断，失败结果记录到 foreground 日志。不切换应用焦点或更改窗口等级。`ForegroundModalGuard` 读取焦点窗口的 AXModal 与直属 AXSheet；通信失败时跳过本轮。窗口属于同一 PID 不能证明是模态窗口，因此普通同应用窗口不再屏蔽后台遮挡判定。系统高层浮窗不被跨层抬高覆盖。

- `ShortcutPreferences` / `ShortcutSettings`：28 项操作的可持久化物理键位与修饰键；先验证完整命令表及去重，再注册新组合，失败回滚旧注册。帮助页及放大菜单从当前配置生成。
- `LayoutPersistence`：在同一 archive 保存 Codable 分区树、customized 标记及可选 tilingPolicy；旧档案缺策略时仍读取布局，并在启用时建立成员基线。分区树以显示器 UUID + Space ID 分区，boot UUID / loginwindow PID / UID 限定会话；只存窗口 PID/ID，不存窗口标题。刷新成员变化、拖拽、方向交换后保存。恢复后重算当前屏幕几何；reconcile 对 customized=false 的自动树按当前默认规则重建，即使成员未变，customized=true 的手动树保留分区结构。练习不持久化，自检注入独立 UserDefaults suite，不覆盖用户布局。

## 安全与失败恢复

- 构建启用 Hardened Runtime，不添加运行时例外 entitlement；`verify_security.sh` 检查签名完整性、runtime 标志及例外，CI 构建也执行。使用系统框架，不允许任意第三方库注入；这不替代 Developer ID 公证。
- `WindowSnapshot` 区分成功枚举、确认排除和读取失败。受影响显示器跳过本次布局协调及保存；Space 归属读取失败也跳过刷新，保留最后确认的分区。
- `LayoutApplication` 仅在 AX 写入且实际几何核验成功后缓存已应用布局。失败或取消使缓存失效，同一请求按 1、2、4、8、15 秒退避重试；新布局和显式刷新可立即重试。
- 放大窗口最小化、应用隐藏或进入原生全屏时，释放该 Space 的放大状态，让剩余窗口继续平铺。
- 练习和自检管理器限制窗口身份集合及焦点来源，不注册全局快捷键、不改用户启用偏好；自检单独短暂验证快捷键注册后立即释放。
- 只有通过单实例检查的主实例拥有退出清理和偏好保存责任；被拒绝的重复实例直接退出。

- `--diagnose-window-levels` / `WindowDiagnostics.m`：显式调用的只读迁移诊断，独立于前台恢复轮询；通过运行时解析的 `SLSGetWindowSubLevel` 查询已知窗口 ID，不读取窗口内容、不使用层级 setter。普通 CG layer 无法反映旧 yabai 遗留的 below 子层级；AX Raise 也不能跨子层级恢复。这种旧窗口状态通过保存工作后重开所属应用处理，不加入永久跨进程层级覆盖。私有 getter 仅在 macOS 27.2 实测，缺失或窗口失效时返回 unknown。

## 跨应用重开的布局记忆

- `WorkspaceWindows` 枚举普通应用在所有 Space 的可调整窗口，排除最小化、隐藏、全屏和共享桌面窗口；使用每用户 archive 中的随机 salt 对 AXDocument、AXIdentifier、AXTitle 做摘要。窗口内容和明文身份不入库。
- `WorkspaceArchive` 独立于登录会话布局缓存，只为平铺窗口记录稳定槽 ID、应用标识、窗口元数据摘要、显示器 UUID、普通 Space 的 ID/索引、相对可用区域的几何、平铺成员与浮动原始尺寸。相同会话只按 Space ID 恢复；跨登录按普通桌面索引恢复，避免系统重用旧 ID。平铺窗口关闭保留槽，分区树也保留关闭窗口的分支；切为浮动立即删除槽与树中对应叶子。旧版浮动记录读取时过滤，不参与匹配恢复。
- `WorkspaceMatcher` 保留仍然存活的窗口绑定，再逐级匹配文档、标识和标题摘要，仅接受唯一对应；应用只存在一个当前窗口和一个保存记录时允许按应用回退。未知/歧义的平铺窗口记录为新槽，浮动窗口不建槽且不进入恢复等待。应用级回退仅允许用于保存时确认只有一个普通层窗口的记录，旧记录默认禁用此回退；明确不同的文档身份不能回退匹配。AXIdentifier 与标题仅在完整窗口集合证明唯一时参与身份匹配；这些资格及应用级回退资格对同一槽只会收紧，不会因其他窗口关闭而自动放宽。旧记录在已获生命周期的管理器启动时保存迁移，即使布局记忆已关闭也会移除旧浮动布局。
- `WorkspaceMemory` 在完整快照和窗口身份稳定后串行恢复，不激活应用或切换用户桌面；位置尺寸以目标屏幕当前可用区域重算并限制在屏幕内。失败窗口最多自动尝试三次，保存记录不被失败后的临时几何覆盖；目标屏幕/Space 不可用时保留记录等待重试。菜单提供开关、显式重试与清除。显式切为浮动时同步遗忘，不依赖开关或轮询；重新平铺后记录新位置。平铺记录中的浮动前尺寸仅用于离开平铺时恢复一次，浮动状态不继续记忆布局。
- `WindowManager` 在平铺前完成记忆协调，未恢复窗口不进入平铺，避免提前改写应恢复的位置；退出时取消异步恢复，以 generation 拒绝迟到结果，空闲时进行最后同步保存。放大中的窗口跳过捕获，避免把临时放大几何当作工作布局；练习、自检和注入的测试枚举不加载用户 archive。

## 状态与更新

菜单栏状态只显示在菜单及辅助功能标签中，不设置瞬时状态的 AppKit tooltip。系统 tooltip 的退出依赖悬停生命周期，在 Mission Control 切换桌面时可残留，因此不承担切换结果通知。

`UpdateController` 提供默认开启的定时检查、手动检查、确认弹窗和可取消下载。`UpdateNetwork` 限定 HTTPS GitHub 主机、重定向、超时及下载大小。`UpdateRelease` 校验正式 release 元数据、目标系统/架构、版本与 SHA-256；`UpdateArchive` 在解压前校验 ZIP 路径、条目类型和大小。`UpdateInstaller` 验证同一 Developer ID 团队、应用标识、版本与 Gatekeeper 评估；当前可写 Applications 安装才能替换。独立 helper 等待原进程正常退出，在目标卷暂存并校验后重命名替换；安装失败回退旧包。更新不触及其他应用、用户布局或辅助功能权限配置。正式发布流程保持人工触发，详见 [RELEASING](RELEASING.md)。
