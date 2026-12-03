# 参考代码来源

iOS 的 RunnerURLSessionInjector.swift、RunnerCaptureModels.swift、RunnerCaptureBuilder.swift 和 RunnerNetworkCapture.swift 改编自用户提供的 Tailo v2.1.0 / TailoCaptureKit。其原文件注明源自 AnywhereKit v1.0.15（jinchengll, 2026/5/15）。保留原始作者注释。

TailoCaptureKit 原 podspec 的授权声明为：Proprietary — Internal development use only。
这些派生文件仅用于内部开发，不适用仓库根目录的 MIT 授权；对外分发前需取得原权利人许可。

其余 SDK 和接收端遵循 Tailo 的四字节长度前缀 JSON 思路重新实现，使用独立协议标识、端口及目标身份校验，不兼容原 Tailo SDK。
