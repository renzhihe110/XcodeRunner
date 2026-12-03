# Xcode Runner

Xcode Runner 是一个原生 macOS 多项目运行与日志工作台。它使用 Xcode 自带的命令行工具完成 iOS Simulator 项目的 Build、Install、Launch、Quick Restart、Stop，也能安全启动和停止物理设备上已经安装的开发者 App。

![Xcode Runner 多项目工作台与运行日志界面](docs/images/xcode-runner.png)

## 当前可用能力

- 顶部项目 Tab，可同时打开多个 `.xcodeproj` 或 `.xcworkspace` 并独立保存选中的 Scheme、Configuration 和 Simulator；物理设备选择不跨进程持久化。
- 支持 Xcode 26.5 与 27.0；命令行版本与当前 Xcode 安装信息不一致，或首次启动组件未准备完成时禁止 Run。
- 枚举当前所有可用的 iOS Simulator（包括 iOS 27.0），按实际 Runtime 显示系统版本；不创建、删除、克隆或下载 Runtime。
- Simulator Run 执行 Build → 产物核验 → Boot → Install → Console Launch → PID 对账 → Unified Log。
- 首次点击 Run 后按钮变为“重新 Run”，编译或运行期间保持可用；再次点击先安全停止当前任务，再完整编译、安装并启动。清理期间连续点击合并为一次请求，Stop 或退出应用会取消待执行的重新 Run；设备、工具链或进程归属不满足条件时仍禁止运行。
- Physical Run 执行真机 Build → 产物核验 → 停止已有 App → Install → Console Launch → 精确主可执行路径的 PID 对账，并记录成功安装的产物。
- 工具栏“直接启动”支持当前真机：读取当前 Scheme / Configuration 的 Bundle ID 与可执行名称，查询设备上的已安装 App，停止已有主进程后重新启动并采集 Console；不编译、不安装、不要求本地 App 产物或 Runner 安装记录。未安装时明确报错，不自动回退 Run；使用的是设备当前版本。
- Quick Restart 支持 Simulator 和真机，复用当前进程生命周期内同一项目、Scheme、Configuration 和设备的最近成功安装，跳过 Build 与 Install；真机会重新查询安装路径与版本，安全停止旧进程并重新连接 Console。更改选择或重启 Xcode Runner 后需先 Run，停止失败或进程身份不明时禁止继续重启。
- Runner 启动的 iOS App 退出后会在后台查找本次运行的系统崩溃报告。匹配后将异常堆栈写入当前运行日志和历史日志，并在日志中提供原始 `.ips` 的保存路径。
- iOS 工具栏的「自动 Attach」按项目保存，默认关闭。开启后，普通 Run 会先附加 LLDB 再让 App 执行。发生崩溃时，在运行日志搜索 `LLDB 崩溃堆栈`，系统生成的 `.ips` 仍会随本次运行收集。
- Stop 仅取消当前项目当前 generation 登记的命令；物理设备 Stop 会先复验 device、bundle、PID、executable 与 launch generation，只对仍归属于本轮的进程执行 SIGTERM，且只在归属保持不变时允许升级 SIGKILL。
- Runtime 支持 Level、Source 和文本筛选；Build 输出与 Runtime 日志分区显示。
- iOS 和 Android 工具栏均提供“清除构建”，主按钮执行当前模式，右侧下拉切换“标准 Clean／深度清理”；每个标签独立选择，重启默认标准。标准模式使用当前 Scheme／配置和平台执行 `xcodebuild clean`，或使用当前工程 Wrapper/JDK 执行 `gradlew clean`，无需连接设备。深度模式在标准 Clean 成功后，再将当前工程对应的 DerivedData 移到废纸篓（iOS，可恢复），或删除工程根目录 `.gradle`（Android）；不删除源码、全局 Gradle 依赖缓存或设备 App。DerivedData 通过实际 Build Settings 和 workspace 归属记录核对；空缓存尚无归属文件时仅接受标准根目录下符合当前工程名称与缓存哈希的路径，自定义路径无法安全确认时明确失败。清理输出实时显示并独立归档，“停止”可取消命令；缓存删除开始后会等待文件操作结束。清理会失效快速重启记录，不清空运行日志。
- Android 工程工具栏独有“同步”（Gradle Sync）和“Kill Gradle”。同步使用当前工程 Wrapper、JDK 与 `assemble` 变体，刷新配置与编译／运行依赖并下载外部制品，不生成 APK、不安装、不要求设备连接，也不执行 Android Studio 的 IDE 模型导入。输出实时进入构建日志并独立归档；“停止”可取消同步。
- Kill Gradle 强制结束当前用户的所有版本 Gradle Daemon、Wrapper／CLI 构建客户端及 Gradle Worker，会中断其他工程和 Android Studio 正在进行的 Gradle 任务；不会匹配普通 Java App 或 Android Studio 主进程。执行期间禁止新建 Runner Gradle 作业，无 Gradle 进程时提示“未发现 Gradle 进程”。
- 实时运行日志主过滤框支持 `package:mine level:error`、`package:com.example tag:MyTag`、`message:"request failed" -tag:Noise`。各字段条件取交集，可与普通文本及筛选面板组合；level 匹配指定及更严重等级，支持 verbose/debug/info/warn/error/assert（不区分大小写）。package:mine 表示当前采集会话的 App，包名快照仅对新版采集的 Android 主进程日志可用，旧记录无包名时不匹配。暂不支持 OR、括号、正则；历史日志搜索仍按整次运行正文匹配。
- Build 页面提供实时 error／warning 诊断列表，可按等级筛选并显示文件、行号和说明；点击诊断暂停自动滚动，定位并高亮对应的原始输出。有明确源码路径和行号时，可通过“打开源码”在 Xcode 中定位该行；无位置的工具错误仍可查看原始日志。
- Build 工具栏“导出日志…”将当前保留的全部 Build 输出保存为 UTF-8 `.log`，包含普通日志和 stderr 标识，不受诊断等级筛选影响。已淘汰的行无法导出，保存面板会提示淘汰数量。新 Build 清空旧诊断，日志淘汰同步移除对应诊断。
- 物理设备当前只提供 App Console，Unified Log 保持禁用。
- Build 单 Tab 保留上限为 50,000 行或 64 MiB，Runtime 单 Tab 保留上限为 300,000 条或 512 MiB；单条消息会被裁剪，淘汰计数在 UI 展示。
- Build 与 Runtime 保留原有内存缓存和实时显示，同时每次 Run、快速重启、直接启动自动单独保存一份历史记录。日志在内存淘汰前后台写盘；“清空日志”只清空实时视图，不删除磁盘历史。手动导出 Runtime 过滤结果的行为保持不变。
- 标题栏“历史日志”或文件菜单“历史日志…”可查看所有工程的历史记录，切换构建／运行日志、分页阅读、搜索本次运行的完整正文并复制选中内容；不会替换当前运行会话。运行中的历史是磁盘快照，点击“刷新”读取新内容。
- 历史保存到 `~/Library/Application Support/XcodeRunner/RunLogs/<作业 UUID>/`，每份包含 `session.json`、`build.jsonl`、`runtime.jsonl`。JSONL 保存等级、时间、来源和正文等元数据；快速重启与直接启动没有构建输出时，对应文件为空。
- 自动保留最近 40 次运行，在启动、创建／结束运行、打开或刷新历史时清理更旧记录；运行中和正在查看的记录受保护，因此可能暂时超过 40 份。历史文件按次数保留，没有总磁盘容量上限。
- 磁盘历史保留的是采集入口按现有单条限制裁剪后的日志，不受列表容量、筛选和清空影响。后台待写数据预算为 16 MiB（包含正在写入的批次）；积压超限只丢弃当时无法入队的记录，队列腾出空间后自动继续保存后续日志，本轮仍提示保存不完整，实时显示继续。日志最多合并等待 50 ms，待写数据达到 256 KiB 时提前刷新，按完整记录批量写入以减少文件写入次数；实际文件写入失败才停止本轮保存。结束运行、读取历史快照和正常退出都会先刷新已入队的日志，强制结束或断电不能保证最后一批持久化。
- 历史每页最多 1,000 条或 4 MiB，支持前后翻页；搜索覆盖所选运行的完整构建或运行日志文件，按当前日志类型分别搜索，匹配结果分页显示。修改关键词会回到第一页并取消旧搜索，后台扫描不阻塞实时日志写盘；不跨多次运行搜索。旧版本运行中尚未落盘的内存日志不会追溯补存。
- 工作区保存项目位置、选择状态及自定义 Tab 标题，主过滤框另存全局最近五条历史。
- 主过滤框提供常用查询补全：输入 `pack`、`lev` 或 `package:mine lev`，下拉显示匹配的命令/等级，仅替换查询末尾词并保留前面条件；引号内不触发。↑↓ 选择、Tab 接受补全、Enter 应用选中项、Esc 关闭，也可直接点击。历史查询单独标注“历史”，选择后恢复整条查询。

## 网络抓包

工具栏“抓包”支持 **Instruments** 与 **SDK 实时** 两种模式，共用请求列表、详情和 HAR 导出。SDK 模式支持 iOS / Android，请按 [SDK 接入说明](SDK/README.md) 将组件加入开发 App；请求发起即显示，完成后补齐响应。Instruments 模式无需 SDK，仍在停止录制后展示。采集中不可切换模式。

以下为 Instruments 模式说明：

工具栏“抓包”与构建日志、运行日志在主窗口内切换，切换 Tab 不会停止采集或清空结果。以当前工程 Scheme 和真机作为目标。先在手机上打开开发 App，或使用 Runner 的“直接启动”，再点击“开始抓包”。采集本身不编译、安装、修改或重启目标 App，不安装抓包证书。

- 基于 Instruments Network / HTTP Traffic，支持可调试 App 经过 URLSession／CFNetwork 的 HTTP 请求；自带网络栈不保证覆盖，业务层加密的正文仍为密文。
- Apple 的底层采集范围为设备级 HTTP 流量，并会写入设备系统日志，结束后最多持续 60 秒。Runner 从原始 XML 的进程列按目标 PID 筛选，只展示归属明确的记录。
- 阅读窗口采用可拖动的左右分栏；请求与响应分别查看，正文与 Headers 分离。JSON 默认格式化并着色，可切换原文或展开内嵌 JSON 字符串（仅改变展示），支持自动换行、11–24 磅字号和复制当前内容。HAR 导出保持原始数据不变。
- 单工作区同时只运行一段录制，最长 300 秒。停止并完成解析后显示请求列表，可筛选 URL、方法、状态码，查看请求／响应头及已记录正文，并导出全部目标条目为 HAR。
- 单次 XML 导入上限 64 MiB，保留最多 10,000 条目标请求，详情展示上限 131,072 字符；展示裁剪不修改 HAR 原始条目。无正文时明确显示“未记录正文”。单条请求 JSON 格式异常时单独跳过并报告数量，其余合法请求仍可查看和导出；XML 文件错误单独报告。
- 关闭面板不会停止采集；退出 Runner 会先发送 SIGINT 并等待录制保存和解析。原始临时 trace/XML 在本轮处理结束后删除，设备系统日志不由 Runner 删除。新录制清空上次内存结果。

## 界面操作名称

界面操作与状态使用中文，保留 Run／重新 Run、Scheme、Debug 等已约定名称和工程配置值。顶部工程 Tab 是唯一的工程切换入口；工具栏“构建日志／运行日志”是唯一的显式日志页面切换入口。构建摘要只展示结果，查找等快捷操作仍可自动切回运行日志。

日志阅读操作显示为“自动换行”“自动跟随”“回到最新”“包含”“排除”“清空日志”；修改显示文案不改变采集、筛选、复制及导出行为。

运行工具栏保留独立的 Run、直接启动和快速重启入口，并常驻显示对应说明。Run 主按钮执行期间显示“正在编译／正在安装／正在启动”等当前阶段；允许重跑时显示“点击重新 Run”，点击仍会先安全停止旧任务再完整编译运行，清理期间重复请求仍合并。窄窗口可横向滚动工具栏访问所有入口。

运行日志单击正文选择整条，拖动精确选择文字，可跨日志连续选择；复制保留首尾所选片段及中间完整正文、缩进和换行。普通单击链接只选择日志，`⌘ + 单击`才打开网页；`⌘ + 单击`非链接位置仍可增减整条选择。复制或取消选择后不自动恢复跟随，需手动点击“回到最新”或开启“自动跟随”。

Runtime 使用单一“自动跟随”开关。关闭跟随或选中、查找日志后显示历史查看提示，并根据日志源区分接收中、连接中、异常、已停止和未开始状态。“回到最新”会清除日志选区，滚动至当前筛选结果末尾并重新开启跟随；新运行默认开启跟随。

## 日志与 Tab 快捷操作

| 快捷键 | 操作 |
| --- | --- |
| `Cmd+F` | 打开独立查找栏，在当前过滤结果的正文中高亮查找，不改变过滤结果。 |
| `Cmd+G` / `Cmd+K` | 聚焦主过滤框并展开最近五条历史。 |
| `Cmd+D` | 清除当前工程 Runtime 日志，包括尚未显示的待发布记录。 |
| `Cmd+P` | 开启／关闭自动跟随，不影响日志采集。 |
| `Cmd+S` | 保存当前 Runtime 过滤结果的正文，保留缩进和换行，导出为 UTF-8 `.log` 文件，默认位置为下载目录。 |
| Cmd + 波浪号所在键（反引号键，不按 Shift） | 向右循环切换工程 Tab。 |

查找栏中 Enter／Shift+Enter 定位下一个／上一个匹配日志，Esc 关闭查找；关闭自动换行时，当前命中行仍会临时展开以显示匹配文字。Cmd+F/G/K 可从 Build 返回 Runtime，其余日志快捷操作只在 Runtime 页面生效；保存面板不会接收工作区快捷键。

主过滤框点击后在下方展开历史，回车或结束编辑时记录非空文本，全局去重保留最近五条，重启后仍可使用。历史支持上下键选择、Enter 应用和 Esc 收起。

可将一个或多个 `.xcworkspace`、`.xcodeproj` 拖入工作区；已打开的工程直接选中。Tab 右键可关闭空闲工程，运行中需先停止。双击标题进入编辑，Enter 或失焦保存、Esc 取消，清空标题恢复工程原名；标题重启后保留，不修改实际工程名称或路径。

## 环境要求

- 当前电脑的 macOS 26.x。
- `/Applications/Xcode.app` 必须为 Xcode 26.5 或 27.0。
- 使用模拟器功能时，需已安装至少一个可用的 iOS Simulator。
- 工程必须具有可共享 Scheme，并且该 Scheme 能唯一解析为一个 iOS Simulator App 产物。
- 使用物理设备功能时，必须恰有一台有线连接、启用 Developer Mode 且具备 Launch Application 与 Process Control 能力的 iOS 设备；目标 App 必须已经安装且未由其他工具运行。

## 生成与运行

仓库已包含 Xcode 工程，克隆后可直接编译运行：

```sh
git clone https://github.com/renzhihe110/XcodeRunner.git
cd XcodeRunner
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -project XcodeRunner.xcodeproj -scheme XcodeRunner -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath .derived-data build CODE_SIGNING_ALLOWED=NO
open '.derived-data/Build/Products/Debug/Xcode Runner.app'
```

也可以在 Xcode 26.5 或 27.0 中打开 `XcodeRunner.xcodeproj` 并运行 `XcodeRunner` Scheme。

只有修改 `project.yml` 后需要重新生成工程，此时先安装 XcodeGen，再在仓库目录执行 `xcodegen generate`。

## 安全与功能边界

- 物理设备 Run 会构建并安装当前项目；Quick Restart 只查询设备与 App、执行安全停止并重新启动 Console，不构建或安装。
- 签名面板只读取本机签名身份和描述文件，不启用在线 Provisioning。只有点击「保存到工程」才写回工程签名设置。
- Simulator Build 沿用工程原有设置，不进行隐藏的第二次 Build。
- 设备 App 不终止未知 PID，不按进程名批量终止；PID 变化时状态降级为 unknown 并跳过 terminate。用户主动点击 Android 的 Kill Gradle 时，按 Gradle Java 主类强制结束当前用户的全部 Gradle 进程。
- 临时结果目录属于单次 Job，权限为 0700；清理前校验路径、目录类型、当前用户与 manifest。
- Xcode Runner 当前为未签名、非沙盒的内部工具，以便读取本地工程和运行 Xcode CLI；分发给其他机器前需要单独完成 Developer ID 签名与公证。

## 已手工验证

在 Xcode 26.5 与 iOS 26.5 Simulator 上完成以下手工场景：

- 工程导入与元数据恢复。
- 完整 Run 和双日志源连接。
- 显式 Stop 与所有子命令/临时目录清理。
- Quick Restart 跳过 Build/Install。
- App 被外部终止后，经独立 PID 对账收敛到 Exited。
- 两个工程同时打开、Tab 切换与独立状态恢复。
- 活动任务下退出 Xcode Runner 时，先完成 Stop All，再退出主进程。

在当前唯一有线物理 iOS 设备上，已通过独立 Gate B 验证以下 CLI 契约：

- `devicectl --console` 启动已安装 App；安装目录前缀证明 Bundle 容器边界，正式 ownership 进一步要求精确匹配该目录下的主可执行文件。
- Console SIGINT 转发与显式 PID SIGTERM 均能使 owned App 收敛退出。
- Launch JSON、Console 根命令和 App 进程是三个独立事件；Launch JSON 在本机样例中延迟到 Console 收敛后才完整可解析。
- 两次 launch generation、根进程和 0700 私有临时目录均完成清理，未触发 SIGKILL。

物理设备适配器已接入 UI 并使用 Xcode 26.5 构建通过；目的地发现、非持久化和外部进程拒绝接管已手工验证。Runner UI 还完成了三条真机动态链路：

- Run → Console → Stop：Running 时精确主进程、受管 Console 根进程与 0700 Job 目录均唯一；Stop 后连续两次主进程查询、Console 根进程和 Job 目录均为 0。
- Console SIGINT → Exited：只向父进程为 Runner 且 JSON 位于当前 Job 目录的唯一 Console 子进程发送信号；UI 自动显示 Exited，随后进程与临时数据全部清零。
- Running → Quit → Stop All：退出回调等待 `stopAllAndWait()` 完成后才结束 Runner；最终 Runner、真机主进程、Console 根进程和 Job 目录均为 0。

真机 App/process URL 可能包含百分号编码；实现和诊断都必须使用 Foundation file URL 语义规范化后再比较。原始 URI path 字符串不能作为 ownership 证据。

按项目约束，没有新增测试 Target 或测试代码，也没有执行自动化测试。

真机 Quick Restart 已在示例工程 / iPhone 上手工验证：完整 Run 后 Restart、双击 Restart 仅发起一次新运行、Stop 后直接 Restart 均成功；每次建立新 PID 和唯一 Console，安装路径与版本保持一致，重启 Job 不产生 Build/Install 产物，旧 Job 清理完成。设备列表中的 disconnected 可能表示空闲开发隧道，发现流程会对可连接的有线真机读取实时 details，再核验连接状态和能力。

## 许可证

本项目采用 [MIT License](LICENSE)。

## Android 工程（第一版）

- 打开或拖入包含 `gradlew` 与 `settings.gradle` / `settings.gradle.kts` 的 Gradle 根目录。使用工程自己的 Wrapper，不修改工程构建脚本。
- 点击“Android 配置”，填写单个构建任务（例如 `:app:assembleDebug`）、APK 路径（相对于根目录或绝对路径）、实际应用包名。Activity 留空时从已安装应用解析 Launcher；也可填写 `.MainActivity` 或完整类名。配置随工程保存。
- 需要本机 Android SDK 的 platform-tools、build-tools 和工程兼容的 JDK。SDK 从 `ANDROID_HOME` / `ANDROID_SDK_ROOT` 或 `~/Library/Android/sdk` 读取；JAVA_HOME 可在工程配置中指定，留空使用环境变量或系统默认 JDK。SDK 环境变量需在启动 Runner 时生效。
- 设备列表来自 `adb devices -l`，支持在线真机和已启动的 Android 模拟器；离线、未授权设备不列为可运行目标。Android 工程与 iOS 工程的设备列表互相隔离。
- Run 执行 Gradle 构建、核对 APK 包名、`adb install -r`、停止已有同包应用、启动并采集应用 logcat。“直接启动”跳过构建安装；可停止后再次直接启动。操作始终绑定所选设备。
- “连接日志 / 断开日志”可独立使用：选好上方设备，再搜索并选择“日志包名”，无需 Run、编译、安装或启动 App。断开日志不停止 App；App 未运行时保持等待，手动重启后继续收日志。设备与日志包名按项目保存，重启 Runner 后恢复；设备离线时保留选择，不自动切换到其他设备。
- 包名列表来自所选设备当前用户的已安装应用，支持包含搜索（忽略大小写）和手动刷新。日志包名独立于构建参数中的包名；Run / 直接启动仍采集其运行配置对应的应用。
- 采集按应用 UID 过滤，涵盖同 UID 的应用子进程，避免固定 PID 导致手动重启后断流。设备需支持 `logcat -v uid`；共享 UID 的多个应用无法可靠区分，会明确提示并拒绝连接。卸载重装或切换 Android 用户后需重新连接；设备断开时提示连接中断，可断开后重连。
- 日志保留设备时间、级别、Tag、PID 与 TID，实时显示并沿用每次运行独立落盘、整次运行搜索、最近 40 次自动清理。不会清空设备的全局 logcat 缓冲区。
- 停止前核对 PID 与进程启动时刻；设备断开或进程身份变化时显示未知状态，不继续停止其他运行。部分限制读取 `/proc` 的设备可能无法建立进程身份。
- 当前只支持单 APK；暂不支持 split APK / AAB、隔离 UID 子进程日志、创建/启动模拟器、Android 截屏及无 SDK 抓包。构建需要先安装并配置好工程所需 SDK/JDK。

Android 构建使用工程自身的 Gradle Wrapper，不强制 `--no-daemon`，也不附加 `clean`、`--rerun-tasks` 或缓存覆盖参数；Daemon、并行构建和缓存遵循 Gradle 工程/用户配置。与 Studio 复用 Daemon 还要求 Gradle 版本、JDK 和 JVM 参数兼容；仅保持 `--console=plain` 供日志显示。

### Android Studio 运行配置

Android 工程顶部的“运行配置”读取 `.idea/workspace.xml`、`.idea/runConfigurations/*.xml` 与 `.run/*.xml` 中保存的 Android App 配置，名称与 Studio 一致；同名共享配置优先。“刷新 Studio 配置”重新读取列表、模块及启动方式，不修改 Studio 文件。

每个入口独立保存 Runner 的构建任务、APK 路径、包名及 JDK。Studio 的 Run Configuration 未保存这些最终构建参数，首次选择新入口后需在“构建参数”中核对填写。模块前缀可确认时提供默认 Debug 任务和标准 APK 路径作为起点；多 Flavor 工程需要改为实际变体（例如 `:demo:all_tool:assembleSetup64Debug`）。旧单份配置按完整模块任务前缀迁移，保留已有设置。

支持默认 Launcher 与指定 Activity；启动入口在刷新时同步自 Studio。深链、清数据、Bundle 安装、特殊安装/启动参数及自定义 Before Launch 任务暂不执行，相关配置禁用运行并在构建参数页说明原因；仍可选择“手动配置”。运行期间禁止切换，已开始的作业使用独立快照。

### iOS 工程签名设置

在主窗口选中 iOS 真机，点击「签名」。当前 Scheme 的 Run 使用主窗口选中的构建配置。切换到其他 Scheme 或 Archive 时，按对应 Scheme 文件的用途解析配置。共用同一 Target 和配置的 Scheme 会同时受到保存操作的影响。缺失 Scheme 文件、同名文件或无法唯一匹配目标时禁止保存并提示原因。

打开 Run 配置时，Runner 根据真机 UDID、Bundle ID、描述文件有效期和本机证书及私钥预选 iOS 开发签名。优先原 Team，其次匹配更精确的 Bundle ID，再优先有效期更长的描述文件。跨 Team 时显示原 Team 和推荐 Team。无法读取真机 UDID、无法确定 Bundle ID 或没有匹配组合时保留原配置并提示原因。Archive 不自动预选。

可以手动调整 Team、描述文件、证书或切回自动管理签名。不可用的描述文件会显示原因并阻止保存。点击「取消」不会修改工程。最终签名和 Capabilities 以 Xcode 构建结果为准。

签名面板默认选择「当前工程的 App 和扩展（全部配置）」，包括 Debug、Release 和自定义配置，保存前会显示目标数量和配置名称。默认范围不修改静态库、框架、聚合 Target 或 Project 级默认值。切换 Scheme 或用途时恢复默认范围。也可以手动选择「当前配置」「当前 Target 的所有配置」或「当前工程的所有 Target 和配置」，最后一项包含框架和静态库等原生 Target。手动签名会检查范围内各配置的 Bundle ID，发现不兼容时阻止保存并指出配置。所有修改先在内存中完成校验，全部成功后一次性原子写入，失败不留下部分修改。

「保存到工程」直接更新范围内配置的签名字段（含 iphoneos 条件），保留其他配置、模拟器条件与工程其余内容。描述文件用 UUID 精确指定。保存前进行外部修改快照检查和语义差异校验，再原子写入；复杂签名条件会拒绝保存并提示在 Xcode 编辑。不会创建或下载签名资源，也不会自动修改 Bundle ID。Workspace 根据 Scheme 引用自动定位具体工程；运行中不可打开签名编辑。
