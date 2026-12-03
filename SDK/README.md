# SDK 实时抓包接入

Runner 的抓包页可切换 **Instruments** 和 **SDK 实时**。Instruments 保持原来的 iOS 录制后解析流程；SDK 模式支持 iOS USB 真机和 adb 已连接的 Android 真机/模拟器。两种模式共用请求列表、详情、筛选和 HAR 导出，同一时刻只运行一种采集。

SDK 不会自动安装到目标 App；需完成下列接入并重新构建开发包。Runner 自身的“开始抓包”不会构建、安装、启动或重启目标 App。

## iOS

将 `SDK/iOS` 作为本地 Swift Package 加入开发 App，添加 `RunnerCaptureKit` 产品。也可在 Podfile 的目标中添加本地 Pod（路径按工程位置调整）：

```ruby
# 只给开发配置链接采集组件。
pod 'RunnerCaptureKit', :path => '/absolute/path/XcodeRunner/SDK/iOS', :configurations => ['Debug']
```

在 App 启动时、业务创建 URLSession 之前调用：

```swift
#if DEBUG
import RunnerCaptureKit
#endif

// App 启动阶段安装 Hook；默认 Release 构建不启动采集。
#if DEBUG
RunnerCaptureKit.start()
#endif
```

若使用 Objective-C 宿主，导入模块后调用 `[RunnerCaptureKit start]`，同样限制在开发配置。SDK 本身采用 Swift 5 模式；CocoaPods Debug 配置需要定义 `DEBUG`（标准 Xcode Debug 默认具备，定制配置请核对）。

覆盖 URLSession 的常用 completion handler、delegate、上传、下载及 AFURLSessionManager 路径。Swift async 路径参考 Tailo 的运行时选择子 Hook，系统版本变化时可能不覆盖，需在实际宿主验证。应尽早调用 start，启动前已经创建的 Session/Task 不保证完整覆盖。它不采集自定义 socket、WebSocket 消息或其他进程。

请求在首次 resume 时发送，完成后用同一 ID 补齐请求正文和响应。文件/普通正文预览均最多 512 KiB；输入流不会被额外读取。流式响应在完成时才汇总，不提供逐块正文展示。

## Android

宿主需要已有 `com.android.library`、`org.jetbrains.kotlin.android` 插件和 OkHttp 4.x。SDK 模块 compileSdk 为 35，可按宿主已安装 SDK 调整。模块使用 compileOnly OkHttp，不向业务包引入第二份网络栈。

在 `settings.gradle` 中添加：

```groovy
// 指向 Runner 仓库里的源码模块。
include ':runner-capture'
project(':runner-capture').projectDir = new File('/absolute/path/XcodeRunner/SDK/Android/runner-capture')
```

在 App 的 `build.gradle` 中添加：

```groovy
dependencies {
    // 正式包不链接采集模块。
    debugImplementation project(':runner-capture')
}
```

**把接入代码放在 `src/debug` 的调试初始化/网络构建逻辑中**。共享源码直接引用 debugImplementation 的类型会导致 Release 编译失败；如果工程没有调试专用入口，可在 `src/debug` / `src/release` 分别提供同名辅助类，Release 实现不引用该 SDK。

```kotlin
// 开发包初始化，必须在使用 interceptor 前启动。
RunnerCapture.start(applicationContext)

// 对需要采集的每个 OkHttpClient 添加一次应用层拦截器。
val client = OkHttpClient.Builder()
    .addInterceptor(RunnerCapture.interceptor)
    .build()
```

上例中的 `RunnerCapture` 导入路径为 `com.xcoderunner.capture.RunnerCapture`。它不自动 Hook 全局 Client，第三方 SDK 自己创建的 Client 需要支持注入拦截器才能采集。

请求进入拦截器时立刻上报；请求正文随实际写出补齐，响应正文随业务读取复制，读到 EOF/关闭/出错时更新同一记录。若业务不读取且不关闭 ResponseBody，记录会保持“请求中”。提前关闭正文会明确标注可能只读取部分内容。SSE 只记录响应头并标注，one-shot/duplex 请求不复制正文。正文最多保留 512 KiB。

如果 App 有业务层加密，需要按宿主拦截器顺序把采集器放到加密前，才能看见业务明文；SDK 不会自行调整其他拦截器顺序。

## 在 Runner 使用

1. 接入后构建安装开发包，在设备上打开目标 App。
2. Runner 选择工程和设备，打开“抓包”，选择“SDK 实时”。Android 工程使用运行配置中的包名；iOS 可使用当前 Scheme 或“已安装 App…”选择开发包。
3. 点击“开始抓包”，等待“SDK 已连接”，再触发网络操作。
4. 请求发起即出现“请求中”；结束后补齐响应、耗时或错误。停止/断连后未完成请求标为“已中断”。停止后可导出 HAR。
5. iOS 若未接入 SDK，可在空闲时切回 Instruments；Android 不提供 Instruments 模式。

## 连接与数据边界

- iOS 通过 usbmuxd，Android 通过本机 adb server 的 5037 端口传输；SDK 监听设备回环地址的 49300–49304，不配置系统 HTTP 代理、不安装证书。
- 协议为四字节大端长度加 JSON，hello 包含协议标识、平台、Bundle ID/包名和 PID。Runner 只接收选定设备、App、进程的连接。与原 Tailo SDK 使用不同端口和协议标识，不能直接连接原 Tailo SDK。
- SDK 不缓存离线历史，请在显示连接成功后触发请求。断连后手动重新开始；不自动重启目标进程。
- Authorization、Cookie、Set-Cookie、X-Api-Key、X-Auth-Token 头会脱敏；URL、正文不做通用脱敏。数据只发给本地调试连接，无远端上报。
- Runner 最多保留 10,000 条请求或 64 MiB 序列化记录，达到上限结束采集并保留已有结果。设备发送队列有容量限制，消费过慢时断开连接。
- HAR 使用 `_capture` 保存来源、状态和截断/错误说明；未完成记录的 HTTP status 为 0，不表示服务端真的返回 0。
- iOS 派生源码的来源与使用范围见 [NOTICE.md](NOTICE.md)。

## 本次验证范围

Mac Debug arm64 构建、iOS SDK 编译检查、Android Kotlin 编译检查及 Runner 模式界面验证。宿主 App 尚需接入；真实设备请求的端到端验证、AFNetworking 与其他 Hook 共存、具体 Android 业务加密顺序需在接入后验证。
