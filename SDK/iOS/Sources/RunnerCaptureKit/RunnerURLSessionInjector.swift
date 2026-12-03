// Adapted from Tailo v2.1.0 / AnywhereKit; internal development use only. See SDK/NOTICE.md.
//
//  RunnerURLSessionInjector.swift
//  RunnerCaptureKit
//
//  移植自 AnywhereKit v1.0.15 AnywhereURLSessionInjector.swift（jinchengll, 2026/5/15）。
//  所有 swizzle 选择子改为 runner_ 前缀，避免与宿主里同时存在的 AnywhereKit（anywherekit_ 前缀）冲突；
//  Mock URLProtocol 注入与 mock 命中标签已删除。
//

import Darwin
import Foundation
import ObjectiveC.runtime

private enum RunnerTaskCaptureAssociation {
    static var startedAtKey: UInt8 = 0
    static var resumedAtKey: UInt8 = 0
    static var metricsKey: UInt8 = 0
    static var metricsDelegateProxyKey: UInt8 = 0
    static var requestBodyDataKey: UInt8 = 0
    static var requestBodySizeKey: UInt8 = 0
}

private extension URLSessionTask {
    var runnerCaptureStartedAt: Date? {
        get { objc_getAssociatedObject(self, &RunnerTaskCaptureAssociation.startedAtKey) as? Date }
        set { objc_setAssociatedObject(self, &RunnerTaskCaptureAssociation.startedAtKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    var runnerCaptureResumedAt: Date? {
        get { objc_getAssociatedObject(self, &RunnerTaskCaptureAssociation.resumedAtKey) as? Date }
        set { objc_setAssociatedObject(self, &RunnerTaskCaptureAssociation.resumedAtKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    var runnerCaptureMetrics: URLSessionTaskMetrics? {
        get { objc_getAssociatedObject(self, &RunnerTaskCaptureAssociation.metricsKey) as? URLSessionTaskMetrics }
        set { objc_setAssociatedObject(self, &RunnerTaskCaptureAssociation.metricsKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    var runnerCaptureRequestBodyData: Data? {
        get { objc_getAssociatedObject(self, &RunnerTaskCaptureAssociation.requestBodyDataKey) as? Data }
        set { objc_setAssociatedObject(self, &RunnerTaskCaptureAssociation.requestBodyDataKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    var runnerCaptureRequestBodySize: Int? {
        get { objc_getAssociatedObject(self, &RunnerTaskCaptureAssociation.requestBodySizeKey) as? Int }
        set { objc_setAssociatedObject(self, &RunnerTaskCaptureAssociation.requestBodySizeKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    func markRunnerCaptureStarted(at date: Date) {
        if let startedAt = runnerCaptureStartedAt, startedAt <= date {
            return
        }
        runnerCaptureStartedAt = date
    }

    func markRunnerCaptureResumed(at date: Date) {
        guard runnerCaptureResumedAt == nil else { return }
        runnerCaptureResumedAt = date
    }

    func installRunnerMetricsCapture(session: URLSession) {
        guard #available(iOS 15.0, *) else { return }
        guard !(delegate is RunnerTaskMetricsDelegateProxy) else { return }
        let originalDelegate = delegate ?? session.delegate as? URLSessionTaskDelegate
        let proxy = RunnerTaskMetricsDelegateProxy(original: originalDelegate)
        objc_setAssociatedObject(self, &RunnerTaskCaptureAssociation.metricsDelegateProxyKey, proxy, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        delegate = proxy
    }
}

@available(iOS 15.0, *)
private final class RunnerTaskMetricsDelegateProxy: NSObject, URLSessionTaskDelegate {
    private let original: URLSessionTaskDelegate?

    init(original: URLSessionTaskDelegate?) {
        self.original = original
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || original?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        original?.responds(to: selector) == true ? original : super.forwardingTarget(for: selector)
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didFinishCollecting metrics: URLSessionTaskMetrics) {
        if let request = task.originalRequest ?? task.currentRequest,
           RunnerNetworkCapture.shouldCollect(request) {
            task.runnerCaptureMetrics = metrics
        }
        original?.urlSession?(session, task: task, didFinishCollecting: metrics)
    }
}

// MARK: - AFNetworking (AFURLSessionManager) capture store

private final class RunnerAFURLSessionCaptureStore {
    private final class CaptureState {
        let startedAt: Date
        var metrics: URLSessionTaskMetrics?
        var response: URLResponse?
        var responseBodyData = Data()
        var responseBodySize = 0
        var requestBodyData: Data?
        var requestBodySize: Int?
        var requestBodyUnavailableReason: String?
        var downloadedFileURL: URL?

        init(startedAt: Date) {
            self.startedAt = startedAt
        }
    }

    private let lock = NSLock()
    private var states: [ObjectIdentifier: CaptureState] = [:]

    func receiveResponse(_ response: URLResponse, for task: URLSessionDataTask) {
        guard let request = task.originalRequest ?? task.currentRequest,
              RunnerNetworkCapture.shouldCollect(request) else { return }
        lock.lock()
        stateLocked(for: task, request: request).response = response
        lock.unlock()
    }

    func appendData(_ data: Data, for task: URLSessionDataTask) {
        guard let request = task.originalRequest ?? task.currentRequest,
              RunnerNetworkCapture.shouldCollect(request) else { return }
        lock.lock()
        let state = stateLocked(for: task, request: request)
        state.responseBodySize += data.count
        state.responseBodyData.append(data.prefix(max(0, 512 * 1024 - state.responseBodyData.count)))
        lock.unlock()
    }

    func finishDownloading(to location: URL, for task: URLSessionDownloadTask) {
        guard let request = task.originalRequest ?? task.currentRequest,
              RunnerNetworkCapture.shouldCollect(request) else { return }
        lock.lock()
        stateLocked(for: task, request: request).downloadedFileURL = location
        lock.unlock()
    }

    func collectMetrics(_ metrics: URLSessionTaskMetrics, for task: URLSessionTask) {
        guard let request = task.originalRequest ?? task.currentRequest,
              RunnerNetworkCapture.shouldCollect(request) else { return }
        task.runnerCaptureMetrics = metrics
        lock.lock()
        states[key(for: task)]?.metrics = metrics
        lock.unlock()
    }

    func finish(_ task: URLSessionTask, error: Error?) {
        let key = key(for: task)
        lock.lock()
        let state = states.removeValue(forKey: key)
        lock.unlock()

        guard let request = task.originalRequest ?? task.currentRequest,
              RunnerNetworkCapture.shouldCollect(request) else { return }
        let fallbackEndedAt = Date()
        let timing = RunnerURLSessionInjector.resolveTiming(
            metrics: state?.metrics,
            task: task,
            fallbackStartedAt: state?.startedAt,
            fallbackEndedAt: fallbackEndedAt
        )
        task.runnerCaptureMetrics = nil
        let responseData: Data?
        let responseBodySize: Int?
        if error == nil, let downloadedFileURL = state?.downloadedFileURL {
            responseData = RunnerURLSessionInjector.fileBodyPreviewData(at: downloadedFileURL)
            responseBodySize = RunnerURLSessionInjector.fileSize(at: downloadedFileURL) ?? responseData?.count
        } else {
            responseData = state?.responseBodyData.isEmpty == false ? state?.responseBodyData : nil
            responseBodySize = state?.responseBodySize
        }
        RunnerNetworkCapture.record(
            request: request,
            task: task,
            requestBodyData: state?.requestBodyData,
            requestBodySize: state?.requestBodySize,
            requestBodyUnavailableReason: state?.requestBodyUnavailableReason,
            response: state?.response ?? task.response,
            data: responseData,
            responseBodySize: responseBodySize,
            error: error,
            startedAt: timing.startedAt,
            endedAt: timing.endedAt,
            networkTiming: timing.details,
            captureSource: "afURLSessionManager"
        )
    }

    private func stateLocked(for task: URLSessionTask, request: URLRequest) -> CaptureState {
        let key = key(for: task)
        if let state = states[key] {
            return state
        }
        let state = CaptureState(
            startedAt: task.runnerCaptureResumedAt ?? task.runnerCaptureStartedAt ?? Date()
        )
        cacheRequestBodyPreview(for: request, task: task, in: state)
        states[key] = state
        return state
    }

    private func key(for task: URLSessionTask) -> ObjectIdentifier {
        ObjectIdentifier(task)
    }

    private func cacheRequestBodyPreview(for request: URLRequest,
                                         task: URLSessionTask,
                                         in state: CaptureState) {
        if let bodySize = task.runnerCaptureRequestBodySize {
            state.requestBodySize = bodySize
            state.requestBodyData = task.runnerCaptureRequestBodyData
        } else if let body = RunnerCaptureBuilder.extractRequestBodyData(from: request), !body.isEmpty {
            state.requestBodySize = body.count
            state.requestBodyData = body
        } else if request.httpBodyStream != nil || (request as NSURLRequest).httpBodyStream != nil {
            state.requestBodySize = Int(request.value(forHTTPHeaderField: "Content-Length") ?? "0") ?? 0
            state.requestBodyUnavailableReason = "httpBodyStream"
        }
    }
}

// MARK: - Injector

final class RunnerURLSessionInjector {
    /// 文件任务可能非常大，上传和下载只采集前 512 KiB。
    private static let fileBodyPreviewBytes = 512 * 1024
    private static var isSetup = false
    private static var didInstallAFHooks = false
    private static let afCaptureStore = RunnerAFURLSessionCaptureStore()

    static func setup() {
        guard !isSetup else { return }
        isSetup = true

        swizzleClass(
            on: URLSession.self,
            original: selector("sessionWithConfiguration:delegate:delegateQueue:"),
            swizzled: selector("runner_sessionWithConfiguration:delegate:delegateQueue:")
        )
        swizzleInstance(on: URLSessionTask.self, original: selector("resume"), swizzled: selector("runner_resume"))
        swizzleInstance(on: URLSession.self, original: selector("dataTaskWithRequest:"), swizzled: selector("runner_dataTaskWithRequest:"))
        swizzleInstance(on: URLSession.self, original: selector("dataTaskWithURL:"), swizzled: selector("runner_dataTaskWithURL:"))
        swizzleInstance(on: URLSession.self, original: selector("uploadTaskWithRequest:fromData:"), swizzled: selector("runner_uploadTaskWithRequest:fromData:"))
        swizzleInstance(on: URLSession.self, original: selector("uploadTaskWithRequest:fromFile:"), swizzled: selector("runner_uploadTaskWithRequest:fromFile:"))
        swizzleInstance(on: URLSession.self, original: selector("uploadTaskWithStreamedRequest:"), swizzled: selector("runner_uploadTaskWithStreamedRequest:"))
        swizzleInstance(on: URLSession.self, original: selector("downloadTaskWithRequest:"), swizzled: selector("runner_downloadTaskWithRequest:"))
        swizzleInstance(on: URLSession.self, original: selector("downloadTaskWithURL:"), swizzled: selector("runner_downloadTaskWithURL:"))
        swizzleInstance(on: URLSession.self, original: selector("dataTaskWithRequest:completionHandler:"), swizzled: selector("runner_dataTaskWithRequest:completionHandler:"))
        swizzleInstance(on: URLSession.self, original: selector("dataTaskWithURL:completionHandler:"), swizzled: selector("runner_dataTaskWithURL:completionHandler:"))
        swizzleInstance(on: URLSession.self, original: selector("uploadTaskWithRequest:fromData:completionHandler:"), swizzled: selector("runner_uploadTaskWithRequest:fromData:completionHandler:"))
        swizzleInstance(on: URLSession.self, original: selector("uploadTaskWithRequest:fromFile:completionHandler:"), swizzled: selector("runner_uploadTaskWithRequest:fromFile:completionHandler:"))
        swizzleInstance(on: URLSession.self, original: selector("downloadTaskWithRequest:completionHandler:"), swizzled: selector("runner_downloadTaskWithRequest:completionHandler:"))
        swizzleInstance(on: URLSession.self, original: selector("downloadTaskWithURL:completionHandler:"), swizzled: selector("runner_downloadTaskWithURL:completionHandler:"))
        // Swift Concurrency 绕过公开的 dataTask 工厂，这两个私有选择子在运行时不一定存在，缺失时自动跳过。
        swizzleInstance(on: URLSession.self, original: selector("_dataTaskWithRequest:delegate:completionHandler:"), swizzled: selector("runner_dataTaskWithRequest:delegate:asyncCompletionHandler:"))
        swizzleInstance(on: URLSession.self, original: selector("_dataTaskWithURL:delegate:completionHandler:"), swizzled: selector("runner_dataTaskWithURL:delegate:asyncCompletionHandler:"))
        setupAFNetworkingHooks()
    }

    private static func selector(_ name: String) -> Selector {
        NSSelectorFromString(name)
    }

    private static func swizzleClass(on cls: AnyClass, original: Selector, swizzled: Selector) {
        guard let originalMethod = class_getClassMethod(cls, original),
              let swizzledMethod = class_getClassMethod(cls, swizzled) else { return }
        method_exchangeImplementations(originalMethod, swizzledMethod)
    }

    private static func swizzleInstance(on cls: AnyClass, original: Selector, swizzled: Selector) {
        guard let originalMethod = class_getInstanceMethod(cls, original),
              let swizzledMethod = class_getInstanceMethod(cls, swizzled) else { return }
        method_exchangeImplementations(originalMethod, swizzledMethod)
    }

    /// +load 阶段 AFURLSessionManager 可能还没注册（比如它在动态库里），server 启动时再补装一次。
    static func setupAFNetworkingHooks() {
        guard !didInstallAFHooks, let cls = NSClassFromString("AFURLSessionManager") else { return }
        didInstallAFHooks = true
        _ = installAFHook(on: cls,
                          original: selector("URLSession:dataTask:didReceiveResponse:completionHandler:"),
                          swizzled: selector("runner_URLSession:dataTask:didReceiveResponse:completionHandler:"))
        _ = installAFHook(on: cls,
                          original: selector("URLSession:dataTask:didReceiveData:"),
                          swizzled: selector("runner_URLSession:dataTask:didReceiveData:"))
        _ = installAFHook(on: cls,
                          original: selector("URLSession:downloadTask:didFinishDownloadingToURL:"),
                          swizzled: selector("runner_URLSession:downloadTask:didFinishDownloadingToURL:"))
        installAFTaskMetricsHook(on: cls)
        _ = installAFHook(on: cls,
                          original: selector("URLSession:task:didCompleteWithError:"),
                          swizzled: selector("runner_URLSession:task:didCompleteWithError:"))
    }

    private static func installAFTaskMetricsHook(on cls: AnyClass) {
        let original = selector("URLSession:task:didFinishCollectingMetrics:")
        let swizzled = selector("runner_URLSession:task:didFinishCollectingMetrics:")
        if class_getInstanceMethod(cls, original) != nil {
            _ = installAFHook(on: cls, original: original, swizzled: swizzled)
            return
        }

        let captureOnly = selector("runner_URLSession:task:captureMetricsWithoutForwarding:")
        guard let method = class_getInstanceMethod(NSObject.self, captureOnly),
              let typeEncoding = method_getTypeEncoding(method) else { return }
        class_addMethod(cls, original, method_getImplementation(method), typeEncoding)
    }

    private static func installAFHook(on cls: AnyClass, original: Selector, swizzled: Selector) -> Bool {
        guard let originalMethod = class_getInstanceMethod(cls, original),
              let swizzledMethod = class_getInstanceMethod(NSObject.self, swizzled),
              let typeEncoding = method_getTypeEncoding(originalMethod) else { return false }
        guard class_addMethod(cls, swizzled, method_getImplementation(swizzledMethod), typeEncoding) else { return false }
        swizzleInstance(on: cls, original: original, swizzled: swizzled)
        return true
    }

    fileprivate static func receiveAFResponse(_ response: URLResponse, for task: URLSessionDataTask) {
        afCaptureStore.receiveResponse(response, for: task)
    }

    fileprivate static func appendAFData(_ data: Data, for task: URLSessionDataTask) {
        afCaptureStore.appendData(data, for: task)
    }

    fileprivate static func finishAFDownloadTask(_ task: URLSessionDownloadTask, location: URL) {
        afCaptureStore.finishDownloading(to: location, for: task)
    }

    fileprivate static func collectAFMetrics(_ metrics: URLSessionTaskMetrics, for task: URLSessionTask) {
        afCaptureStore.collectMetrics(metrics, for: task)
    }

    fileprivate static func finishAFTask(_ task: URLSessionTask, error: Error?) {
        afCaptureStore.finish(task, error: error)
    }

    private static func isAFURLSessionManager(_ delegate: URLSessionDelegate) -> Bool {
        guard let afClass = NSClassFromString("AFURLSessionManager") else { return false }
        var currentClass: AnyClass? = object_getClass(delegate as AnyObject)
        while let cls = currentClass {
            if cls === afClass {
                return true
            }
            currentClass = class_getSuperclass(cls)
        }
        return false
    }

    static func wrapDelegate(_ delegate: URLSessionDelegate?) -> URLSessionDelegate? {
        guard let delegate else { return nil }
        if isAFURLSessionManager(delegate) {
            return delegate
        }
        guard !(delegate is RunnerURLSessionDelegateProxy) else {
            return delegate
        }
        return RunnerURLSessionDelegateProxy(original: delegate)
    }

    static func fileBodyPreviewData(at location: URL?) -> Data? {
        guard let location, let handle = try? FileHandle(forReadingFrom: location) else { return nil }
        defer { try? handle.close() }
        return handle.readData(ofLength: fileBodyPreviewBytes)
    }

    static func fileSize(at location: URL?) -> Int? {
        guard let location,
              let values = try? location.resourceValues(forKeys: [.fileSizeKey]),
              let fileSize = values.fileSize else { return nil }
        return fileSize
    }

    fileprivate static func resolveTiming(metrics: URLSessionTaskMetrics?,
                                          task: URLSessionTask,
                                          fallbackStartedAt: Date?,
                                          fallbackEndedAt: Date) -> (startedAt: Date, endedAt: Date, details: RunnerCapturedTiming?) {
        let resolvedMetrics = metrics ?? task.runnerCaptureMetrics
        let details = capturedTiming(from: resolvedMetrics)
        let transactionStarts = resolvedMetrics?.transactionMetrics.compactMap(\.fetchStartDate) ?? []
        let transactionEnds = resolvedMetrics?.transactionMetrics.compactMap(\.responseEndDate) ?? []
        if let startedAt = transactionStarts.min(),
           let endedAt = transactionEnds.max(),
           endedAt >= startedAt {
            return (startedAt, endedAt, details)
        }

        let startedAt = task.runnerCaptureResumedAt
            ?? fallbackStartedAt
            ?? task.runnerCaptureStartedAt
            ?? resolvedMetrics?.taskInterval.start
            ?? fallbackEndedAt
        let metricsEndedAt = resolvedMetrics?.taskInterval.end
        let endedAt = metricsEndedAt.flatMap { $0 >= startedAt ? $0 : nil } ?? fallbackEndedAt
        return (startedAt, max(startedAt, endedAt), details)
    }

    fileprivate static func resolveTiming(task: URLSessionTask?,
                                          fallbackStartedAt: Date,
                                          fallbackEndedAt: Date) -> (startedAt: Date, endedAt: Date, details: RunnerCapturedTiming?) {
        guard let task else {
            return (fallbackStartedAt, max(fallbackStartedAt, fallbackEndedAt), nil)
        }
        return resolveTiming(metrics: nil, task: task, fallbackStartedAt: fallbackStartedAt, fallbackEndedAt: fallbackEndedAt)
    }

    private static func capturedTiming(from metrics: URLSessionTaskMetrics?) -> RunnerCapturedTiming? {
        guard let transactions = metrics?.transactionMetrics, !transactions.isEmpty else { return nil }

        let timing = RunnerCapturedTiming(
            dnsMs: summedDuration(in: transactions) {
                ($0.domainLookupStartDate, $0.domainLookupEndDate)
            },
            connectMs: summedDuration(in: transactions) { transaction in
                guard let startedAt = transaction.connectStartDate else {
                    return (nil, nil)
                }
                let tlsStartedAt = transaction.secureConnectionStartDate.flatMap { $0 >= startedAt ? $0 : nil }
                return (startedAt, tlsStartedAt ?? transaction.connectEndDate)
            },
            tlsMs: summedDuration(in: transactions) {
                ($0.secureConnectionStartDate, $0.secureConnectionEndDate)
            },
            requestSendMs: summedDuration(in: transactions) {
                ($0.requestStartDate, $0.requestEndDate)
            },
            waitingMs: summedDuration(in: transactions) {
                ($0.requestEndDate, $0.responseStartDate)
            },
            responseReceiveMs: summedDuration(in: transactions) {
                ($0.responseStartDate, $0.responseEndDate)
            }
        )
        return timing.hasMeasurements ? timing : nil
    }

    private static func summedDuration(in transactions: [URLSessionTaskTransactionMetrics],
                                       interval: (URLSessionTaskTransactionMetrics) -> (Date?, Date?)) -> Int64? {
        var totalMilliseconds: TimeInterval = 0
        var hasMeasurement = false
        for transaction in transactions {
            let dates = interval(transaction)
            guard let startedAt = dates.0, let endedAt = dates.1, endedAt >= startedAt else { continue }
            hasMeasurement = true
            totalMilliseconds += endedAt.timeIntervalSince(startedAt) * 1_000
        }
        guard hasMeasurement else { return nil }
        guard totalMilliseconds > 0 else { return 0 }
        return max(1, Int64(totalMilliseconds.rounded()))
    }

    static func originalSession(configuration: URLSessionConfiguration,
                                delegate: URLSessionDelegate?,
                                delegateQueue queue: OperationQueue?) -> URLSession {
        typealias Function = @convention(c) (AnyClass, Selector, URLSessionConfiguration, URLSessionDelegate?, OperationQueue?) -> URLSession
        let selector = selector("runner_sessionWithConfiguration:delegate:delegateQueue:")
        guard let method = class_getClassMethod(URLSession.self, selector) else {
            return URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
        }
        let function = unsafeBitCast(method_getImplementation(method), to: Function.self)
        return function(URLSession.self, selector, configuration, delegate, queue)
    }
}

// MARK: - AFURLSessionManager 委托回调 hook（运行时 class_addMethod 到 AF 类上）

private extension NSObject {
    @objc(runner_URLSession:dataTask:didReceiveResponse:completionHandler:)
    func runner_URLSession(_ session: URLSession,
                          dataTask: URLSessionDataTask,
                          didReceive response: URLResponse,
                          completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        RunnerURLSessionInjector.receiveAFResponse(response, for: dataTask)
        runner_URLSession(session, dataTask: dataTask, didReceive: response, completionHandler: completionHandler)
    }

    @objc(runner_URLSession:dataTask:didReceiveData:)
    func runner_URLSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        RunnerURLSessionInjector.appendAFData(data, for: dataTask)
        runner_URLSession(session, dataTask: dataTask, didReceive: data)
    }

    @objc(runner_URLSession:downloadTask:didFinishDownloadingToURL:)
    func runner_URLSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        RunnerURLSessionInjector.finishAFDownloadTask(downloadTask, location: location)
        runner_URLSession(session, downloadTask: downloadTask, didFinishDownloadingTo: location)
    }

    @objc(runner_URLSession:task:didFinishCollectingMetrics:)
    func runner_URLSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        RunnerURLSessionInjector.collectAFMetrics(metrics, for: task)
        runner_URLSession(session, task: task, didFinishCollecting: metrics)
    }

    @objc(runner_URLSession:task:captureMetricsWithoutForwarding:)
    func runner_URLSession(_ session: URLSession, task: URLSessionTask, captureMetricsWithoutForwarding metrics: URLSessionTaskMetrics) {
        RunnerURLSessionInjector.collectAFMetrics(metrics, for: task)
    }

    @objc(runner_URLSession:task:didCompleteWithError:)
    func runner_URLSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        RunnerURLSessionInjector.finishAFTask(task, error: error)
        runner_URLSession(session, task: task, didCompleteWithError: error)
    }
}

// MARK: - URLSessionTask lifecycle hook

private extension URLSessionTask {
    @objc(runner_resume)
    func runner_resume() {
        if let request = originalRequest ?? currentRequest,
           RunnerNetworkCapture.shouldCollect(request) {
            markRunnerCaptureResumed(at: Date())
            RunnerNetworkCapture.begin(request: request, task: self, body: runnerCaptureRequestBodyData, bodySize: runnerCaptureRequestBodySize)
        }
        runner_resume()
    }
}

// MARK: - URLSession class factory hook（只为包一层 delegate 代理）

private extension URLSession {
    @objc(runner_sessionWithConfiguration:delegate:delegateQueue:)
    static func runner_sessionWithConfiguration(_ configuration: URLSessionConfiguration,
                                               delegate: URLSessionDelegate?,
                                               delegateQueue queue: OperationQueue?) -> URLSession {
        RunnerURLSessionInjector.originalSession(
            configuration: configuration,
            delegate: RunnerURLSessionInjector.wrapDelegate(delegate),
            delegateQueue: queue
        )
    }
}

// MARK: - URLSession task creation hooks

extension URLSession {
    @objc(runner_dataTaskWithRequest:)
    func runner_dataTask(with request: URLRequest) -> URLSessionDataTask {
        let startedAt = RunnerNetworkCapture.shouldCollect(request) ? Date() : nil
        let task = runner_dataTask(with: request)
        if let startedAt {
            task.markRunnerCaptureStarted(at: startedAt)
        }
        return task
    }

    @objc(runner_dataTaskWithURL:)
    func runner_dataTask(with url: URL) -> URLSessionDataTask {
        let request = URLRequest(url: url)
        let startedAt = RunnerNetworkCapture.shouldCollect(request) ? Date() : nil
        let task = runner_dataTask(with: url)
        if let startedAt {
            task.markRunnerCaptureStarted(at: startedAt)
        }
        return task
    }

    @objc(runner_uploadTaskWithRequest:fromData:)
    func runner_uploadTask(with request: URLRequest, from bodyData: Data) -> URLSessionUploadTask {
        let startedAt = RunnerNetworkCapture.shouldCollect(request) ? Date() : nil
        let task = runner_uploadTask(with: request, from: bodyData)
        if let startedAt {
            task.markRunnerCaptureStarted(at: startedAt)
            task.runnerCaptureRequestBodyData = bodyData
            task.runnerCaptureRequestBodySize = bodyData.count
        }
        return task
    }

    @objc(runner_uploadTaskWithRequest:fromFile:)
    func runner_uploadTask(with request: URLRequest, fromFile fileURL: URL) -> URLSessionUploadTask {
        let startedAt = RunnerNetworkCapture.shouldCollect(request) ? Date() : nil
        let task = runner_uploadTask(with: request, fromFile: fileURL)
        if let startedAt {
            task.markRunnerCaptureStarted(at: startedAt)
            task.runnerCaptureRequestBodyData = RunnerURLSessionInjector.fileBodyPreviewData(at: fileURL)
            task.runnerCaptureRequestBodySize = RunnerURLSessionInjector.fileSize(at: fileURL)
        }
        return task
    }

    @objc(runner_uploadTaskWithStreamedRequest:)
    func runner_uploadTask(withStreamedRequest request: URLRequest) -> URLSessionUploadTask {
        let startedAt = RunnerNetworkCapture.shouldCollect(request) ? Date() : nil
        let task = runner_uploadTask(withStreamedRequest: request)
        if let startedAt {
            task.markRunnerCaptureStarted(at: startedAt)
        }
        return task
    }

    @objc(runner_downloadTaskWithRequest:)
    func runner_downloadTask(with request: URLRequest) -> URLSessionDownloadTask {
        let startedAt = RunnerNetworkCapture.shouldCollect(request) ? Date() : nil
        let task = runner_downloadTask(with: request)
        if let startedAt {
            task.markRunnerCaptureStarted(at: startedAt)
        }
        return task
    }

    @objc(runner_downloadTaskWithURL:)
    func runner_downloadTask(with url: URL) -> URLSessionDownloadTask {
        let request = URLRequest(url: url)
        let startedAt = RunnerNetworkCapture.shouldCollect(request) ? Date() : nil
        let task = runner_downloadTask(with: url)
        if let startedAt {
            task.markRunnerCaptureStarted(at: startedAt)
        }
        return task
    }
}

// MARK: - URLSession completion handler and Swift Concurrency hooks

extension URLSession {
    @objc(runner_dataTaskWithRequest:delegate:asyncCompletionHandler:)
    func runner_asyncDataTask(with request: URLRequest,
                             delegate: AnyObject?,
                             completionHandler: @escaping (Data?, URLResponse?, Error?) -> Void) -> URLSessionDataTask {
        guard RunnerNetworkCapture.shouldCollect(request) else {
            return runner_asyncDataTask(with: request, delegate: delegate, completionHandler: completionHandler)
        }
        let startedAt = Date()
        var task: URLSessionDataTask?
        task = runner_asyncDataTask(with: request, delegate: delegate) { data, response, error in
            let endedAt = Date()
            let timing = RunnerURLSessionInjector.resolveTiming(task: task, fallbackStartedAt: startedAt, fallbackEndedAt: endedAt)
            task?.runnerCaptureMetrics = nil
            let requestBodyData = RunnerCaptureBuilder.extractRequestBodyData(from: request)
            RunnerNetworkCapture.record(
                request: request,
                task: task,
                requestBodyData: requestBodyData,
                requestBodySize: requestBodyData?.count,
                response: response,
                data: data,
                responseBodySize: data?.count,
                error: error,
                startedAt: timing.startedAt,
                endedAt: timing.endedAt,
                networkTiming: timing.details,
                captureSource: "swiftConcurrency"
            )
            completionHandler(data, response, error)
        }
        task?.markRunnerCaptureStarted(at: startedAt)
        task?.installRunnerMetricsCapture(session: self)
        return task!
    }

    @objc(runner_dataTaskWithURL:delegate:asyncCompletionHandler:)
    func runner_asyncDataTask(with url: URL,
                             delegate: AnyObject?,
                             completionHandler: @escaping (Data?, URLResponse?, Error?) -> Void) -> URLSessionDataTask {
        let request = URLRequest(url: url)
        guard RunnerNetworkCapture.shouldCollect(request) else {
            return runner_asyncDataTask(with: url, delegate: delegate, completionHandler: completionHandler)
        }
        let startedAt = Date()
        var task: URLSessionDataTask?
        task = runner_asyncDataTask(with: url, delegate: delegate) { data, response, error in
            let endedAt = Date()
            let timing = RunnerURLSessionInjector.resolveTiming(task: task, fallbackStartedAt: startedAt, fallbackEndedAt: endedAt)
            task?.runnerCaptureMetrics = nil
            RunnerNetworkCapture.record(
                request: request,
                task: task,
                response: response,
                data: data,
                responseBodySize: data?.count,
                error: error,
                startedAt: timing.startedAt,
                endedAt: timing.endedAt,
                networkTiming: timing.details,
                captureSource: "swiftConcurrency"
            )
            completionHandler(data, response, error)
        }
        task?.markRunnerCaptureStarted(at: startedAt)
        task?.installRunnerMetricsCapture(session: self)
        return task!
    }

    @objc(runner_dataTaskWithRequest:completionHandler:)
    func runner_dataTask(with request: URLRequest,
                        completionHandler: @escaping (Data?, URLResponse?, Error?) -> Void) -> URLSessionDataTask {
        guard RunnerNetworkCapture.shouldCollect(request) else {
            return runner_dataTask(with: request, completionHandler: completionHandler)
        }
        let startedAt = Date()
        var task: URLSessionDataTask?
        task = runner_dataTask(with: request) { data, response, error in
            let endedAt = Date()
            let timing = RunnerURLSessionInjector.resolveTiming(task: task, fallbackStartedAt: startedAt, fallbackEndedAt: endedAt)
            task?.runnerCaptureMetrics = nil
            RunnerNetworkCapture.record(
                request: request,
                task: task,
                response: response,
                data: data,
                responseBodySize: data?.count,
                error: error,
                startedAt: timing.startedAt,
                endedAt: timing.endedAt,
                networkTiming: timing.details,
                captureSource: "completionHandler"
            )
            completionHandler(data, response, error)
        }
        task?.markRunnerCaptureStarted(at: startedAt)
        task?.installRunnerMetricsCapture(session: self)
        return task!
    }

    @objc(runner_dataTaskWithURL:completionHandler:)
    func runner_dataTask(with url: URL,
                        completionHandler: @escaping (Data?, URLResponse?, Error?) -> Void) -> URLSessionDataTask {
        let request = URLRequest(url: url)
        guard RunnerNetworkCapture.shouldCollect(request) else {
            return runner_dataTask(with: url, completionHandler: completionHandler)
        }
        let startedAt = Date()
        var task: URLSessionDataTask?
        task = runner_dataTask(with: url) { data, response, error in
            let endedAt = Date()
            let timing = RunnerURLSessionInjector.resolveTiming(task: task, fallbackStartedAt: startedAt, fallbackEndedAt: endedAt)
            task?.runnerCaptureMetrics = nil
            RunnerNetworkCapture.record(
                request: request,
                task: task,
                response: response,
                data: data,
                responseBodySize: data?.count,
                error: error,
                startedAt: timing.startedAt,
                endedAt: timing.endedAt,
                networkTiming: timing.details,
                captureSource: "completionHandler"
            )
            completionHandler(data, response, error)
        }
        task?.markRunnerCaptureStarted(at: startedAt)
        task?.installRunnerMetricsCapture(session: self)
        return task!
    }

    @objc(runner_uploadTaskWithRequest:fromData:completionHandler:)
    func runner_uploadTask(with request: URLRequest,
                          from bodyData: Data,
                          completionHandler: @escaping (Data?, URLResponse?, Error?) -> Void) -> URLSessionUploadTask {
        guard RunnerNetworkCapture.shouldCollect(request) else {
            return runner_uploadTask(with: request, from: bodyData, completionHandler: completionHandler)
        }
        let capturedRequestBody = bodyData
        let requestBodySize = bodyData.count
        let startedAt = Date()
        var task: URLSessionUploadTask?
        task = runner_uploadTask(with: request, from: bodyData) { data, response, error in
            let endedAt = Date()
            let timing = RunnerURLSessionInjector.resolveTiming(task: task, fallbackStartedAt: startedAt, fallbackEndedAt: endedAt)
            task?.runnerCaptureMetrics = nil
            RunnerNetworkCapture.record(
                request: request,
                task: task,
                requestBodyData: capturedRequestBody,
                requestBodySize: requestBodySize,
                response: response,
                data: data,
                responseBodySize: data?.count,
                error: error,
                startedAt: timing.startedAt,
                endedAt: timing.endedAt,
                networkTiming: timing.details,
                captureSource: "completionHandler"
            )
            completionHandler(data, response, error)
        }
        task?.markRunnerCaptureStarted(at: startedAt)
        task?.installRunnerMetricsCapture(session: self)
        return task!
    }

    @objc(runner_uploadTaskWithRequest:fromFile:completionHandler:)
    func runner_uploadTask(with request: URLRequest,
                          fromFile fileURL: URL,
                          completionHandler: @escaping (Data?, URLResponse?, Error?) -> Void) -> URLSessionUploadTask {
        guard RunnerNetworkCapture.shouldCollect(request) else {
            return runner_uploadTask(with: request, fromFile: fileURL, completionHandler: completionHandler)
        }
        let capturedRequestBody = RunnerURLSessionInjector.fileBodyPreviewData(at: fileURL)
        let requestBodySize = RunnerURLSessionInjector.fileSize(at: fileURL)
        let startedAt = Date()
        var task: URLSessionUploadTask?
        task = runner_uploadTask(with: request, fromFile: fileURL) { data, response, error in
            let endedAt = Date()
            let timing = RunnerURLSessionInjector.resolveTiming(task: task, fallbackStartedAt: startedAt, fallbackEndedAt: endedAt)
            task?.runnerCaptureMetrics = nil
            RunnerNetworkCapture.record(
                request: request,
                task: task,
                requestBodyData: capturedRequestBody,
                requestBodySize: requestBodySize,
                response: response,
                data: data,
                responseBodySize: data?.count,
                error: error,
                startedAt: timing.startedAt,
                endedAt: timing.endedAt,
                networkTiming: timing.details,
                captureSource: "completionHandler"
            )
            completionHandler(data, response, error)
        }
        task?.markRunnerCaptureStarted(at: startedAt)
        task?.installRunnerMetricsCapture(session: self)
        return task!
    }

    @objc(runner_downloadTaskWithRequest:completionHandler:)
    func runner_downloadTask(with request: URLRequest,
                            completionHandler: @escaping (URL?, URLResponse?, Error?) -> Void) -> URLSessionDownloadTask {
        guard RunnerNetworkCapture.shouldCollect(request) else {
            return runner_downloadTask(with: request, completionHandler: completionHandler)
        }
        let startedAt = Date()
        var task: URLSessionDownloadTask?
        task = runner_downloadTask(with: request) { location, response, error in
            let endedAt = Date()
            let timing = RunnerURLSessionInjector.resolveTiming(task: task, fallbackStartedAt: startedAt, fallbackEndedAt: endedAt)
            task?.runnerCaptureMetrics = nil
            RunnerNetworkCapture.record(
                request: request,
                task: task,
                response: response,
                data: RunnerURLSessionInjector.fileBodyPreviewData(at: location),
                responseBodySize: RunnerURLSessionInjector.fileSize(at: location),
                error: error,
                startedAt: timing.startedAt,
                endedAt: timing.endedAt,
                networkTiming: timing.details,
                captureSource: "completionHandler"
            )
            completionHandler(location, response, error)
        }
        task?.markRunnerCaptureStarted(at: startedAt)
        task?.installRunnerMetricsCapture(session: self)
        return task!
    }

    @objc(runner_downloadTaskWithURL:completionHandler:)
    func runner_downloadTask(with url: URL,
                            completionHandler: @escaping (URL?, URLResponse?, Error?) -> Void) -> URLSessionDownloadTask {
        let request = URLRequest(url: url)
        guard RunnerNetworkCapture.shouldCollect(request) else {
            return runner_downloadTask(with: url, completionHandler: completionHandler)
        }
        let startedAt = Date()
        var task: URLSessionDownloadTask?
        task = runner_downloadTask(with: url) { location, response, error in
            let endedAt = Date()
            let timing = RunnerURLSessionInjector.resolveTiming(task: task, fallbackStartedAt: startedAt, fallbackEndedAt: endedAt)
            task?.runnerCaptureMetrics = nil
            RunnerNetworkCapture.record(
                request: request,
                task: task,
                response: response,
                data: RunnerURLSessionInjector.fileBodyPreviewData(at: location),
                responseBodySize: RunnerURLSessionInjector.fileSize(at: location),
                error: error,
                startedAt: timing.startedAt,
                endedAt: timing.endedAt,
                networkTiming: timing.details,
                captureSource: "completionHandler"
            )
            completionHandler(location, response, error)
        }
        task?.markRunnerCaptureStarted(at: startedAt)
        task?.installRunnerMetricsCapture(session: self)
        return task!
    }
}

// MARK: - Delegate proxy

private enum RunnerObjectiveCMessageDispatcher {
    /// ObjC 委托可能只实现了可选回调却没有正式声明协议，这里按选择子直接派发，保证嵌套代理也能继续转发。
    private static let objcMessageSend: UnsafeMutableRawPointer = {
        guard let processHandle = dlopen(nil, RTLD_NOW),
              let symbol = dlsym(processHandle, "objc_msgSend") else {
            fatalError("Unable to resolve objc_msgSend")
        }
        return symbol
    }()

    @discardableResult
    static func sendIfResponds<Function>(to target: URLSessionDelegate,
                                         selector: Selector,
                                         as functionType: Function.Type,
                                         invocation: (Function) -> Void) -> Bool {
        guard target.responds(to: selector) else { return false }
        invocation(unsafeBitCast(objcMessageSend, to: functionType))
        return true
    }
}

final class RunnerURLSessionDelegateProxy: NSObject,
                                          URLSessionDelegate,
                                          URLSessionTaskDelegate,
                                          URLSessionDataDelegate,
                                          URLSessionDownloadDelegate {
    private final class CaptureState {
        let startedAt: Date
        var metrics: URLSessionTaskMetrics?
        var response: URLResponse?
        var data = Data()
        var responseBodySize = 0
        var requestBodyData = Data()
        var requestBodySize = 0
        var requestBodyUnavailableReason: String?

        init(startedAt: Date) {
            self.startedAt = startedAt
        }
    }

    private let original: URLSessionDelegate
    private let lock = NSLock()
    private var states: [Int: CaptureState] = [:]

    init(original: URLSessionDelegate) {
        self.original = original
    }

    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || original.responds(to: aSelector)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        original.responds(to: aSelector) ? original : super.forwardingTarget(for: aSelector)
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        original.urlSession?(session, didBecomeInvalidWithError: error)
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let selector = #selector(URLSessionTaskDelegate.urlSession(_:task:didReceive:completionHandler:))
        typealias CompletionHandler = @convention(block) (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        typealias Function = @convention(c) (AnyObject, Selector, URLSession, URLSessionTask, URLAuthenticationChallenge, CompletionHandler) -> Void
        let wasForwarded = RunnerObjectiveCMessageDispatcher.sendIfResponds(to: original, selector: selector, as: Function.self) { function in
            let handler: CompletionHandler = completionHandler
            function(original as AnyObject, selector, session, task, challenge, handler)
        }
        if !wasForwarded {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        cacheRequestBodyIfNeeded(for: task)
        let selector = #selector(URLSessionTaskDelegate.urlSession(_:task:didSendBodyData:totalBytesSent:totalBytesExpectedToSend:))
        typealias Function = @convention(c) (AnyObject, Selector, URLSession, URLSessionTask, Int64, Int64, Int64) -> Void
        RunnerObjectiveCMessageDispatcher.sendIfResponds(to: original, selector: selector, as: Function.self) { function in
            function(original as AnyObject, selector, session, task, bytesSent, totalBytesSent, totalBytesExpectedToSend)
        }
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    needNewBodyStream completionHandler: @escaping (InputStream?) -> Void) {
        let selector = #selector(URLSessionTaskDelegate.urlSession(_:task:needNewBodyStream:))
        typealias CompletionHandler = @convention(block) (InputStream?) -> Void
        typealias Function = @convention(c) (AnyObject, Selector, URLSession, URLSessionTask, CompletionHandler) -> Void
        let wasForwarded = RunnerObjectiveCMessageDispatcher.sendIfResponds(to: original, selector: selector, as: Function.self) { function in
            let handler: CompletionHandler = completionHandler
            function(original as AnyObject, selector, session, task, handler)
        }
        if !wasForwarded {
            completionHandler(nil)
        }
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        let selector = #selector(URLSessionTaskDelegate.urlSession(_:task:willPerformHTTPRedirection:newRequest:completionHandler:))
        typealias CompletionHandler = @convention(block) (URLRequest?) -> Void
        typealias Function = @convention(c) (AnyObject, Selector, URLSession, URLSessionTask, HTTPURLResponse, URLRequest, CompletionHandler) -> Void
        let wasForwarded = RunnerObjectiveCMessageDispatcher.sendIfResponds(to: original, selector: selector, as: Function.self) { function in
            let handler: CompletionHandler = completionHandler
            function(original as AnyObject, selector, session, task, response, request, handler)
        }
        if !wasForwarded {
            completionHandler(request)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        if let request = task.originalRequest ?? task.currentRequest,
           RunnerNetworkCapture.shouldCollect(request) {
            task.runnerCaptureMetrics = metrics
            updateCapture(for: task) { $0.metrics = metrics }
        }
        let selector = #selector(URLSessionTaskDelegate.urlSession(_:task:didFinishCollecting:))
        typealias Function = @convention(c) (AnyObject, Selector, URLSession, URLSessionTask, URLSessionTaskMetrics) -> Void
        RunnerObjectiveCMessageDispatcher.sendIfResponds(to: original, selector: selector, as: Function.self) { function in
            function(original as AnyObject, selector, session, task, metrics)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let selector = #selector(URLSessionTaskDelegate.urlSession(_:task:didCompleteWithError:))
        typealias Function = @convention(c) (AnyObject, Selector, URLSession, URLSessionTask, Error?) -> Void
        RunnerObjectiveCMessageDispatcher.sendIfResponds(to: original, selector: selector, as: Function.self) { function in
            function(original as AnyObject, selector, session, task, error)
        }
        if task is URLSessionDownloadTask, error == nil {
            return
        }
        finishCapture(for: task, error: error, downloadedFileURL: nil)
    }

    func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        let selector = #selector(URLSessionTaskDelegate.urlSession(_:taskIsWaitingForConnectivity:))
        typealias Function = @convention(c) (AnyObject, Selector, URLSession, URLSessionTask) -> Void
        RunnerObjectiveCMessageDispatcher.sendIfResponds(to: original, selector: selector, as: Function.self) { function in
            function(original as AnyObject, selector, session, task)
        }
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        startCaptureIfNeeded(for: dataTask)
        updateCapture(for: dataTask) { $0.response = response }

        let selector = #selector(URLSessionDataDelegate.urlSession(_:dataTask:didReceive:completionHandler:))
        typealias CompletionHandler = @convention(block) (URLSession.ResponseDisposition) -> Void
        typealias Function = @convention(c) (AnyObject, Selector, URLSession, URLSessionDataTask, URLResponse, CompletionHandler) -> Void
        let wasForwarded = RunnerObjectiveCMessageDispatcher.sendIfResponds(to: original, selector: selector, as: Function.self) { function in
            let handler: CompletionHandler = completionHandler
            function(original as AnyObject, selector, session, dataTask, response, handler)
        }
        if !wasForwarded {
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        appendResponseData(data, for: dataTask)
        let selector = #selector(URLSessionDataDelegate.urlSession(_:dataTask:didReceive:))
        typealias Function = @convention(c) (AnyObject, Selector, URLSession, URLSessionDataTask, Data) -> Void
        RunnerObjectiveCMessageDispatcher.sendIfResponds(to: original, selector: selector, as: Function.self) { function in
            function(original as AnyObject, selector, session, dataTask, data)
        }
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    willCacheResponse proposedResponse: CachedURLResponse,
                    completionHandler: @escaping (CachedURLResponse?) -> Void) {
        let selector = #selector(URLSessionDataDelegate.urlSession(_:dataTask:willCacheResponse:completionHandler:))
        typealias CompletionHandler = @convention(block) (CachedURLResponse?) -> Void
        typealias Function = @convention(c) (AnyObject, Selector, URLSession, URLSessionDataTask, CachedURLResponse, CompletionHandler) -> Void
        let wasForwarded = RunnerObjectiveCMessageDispatcher.sendIfResponds(to: original, selector: selector, as: Function.self) { function in
            let handler: CompletionHandler = completionHandler
            function(original as AnyObject, selector, session, dataTask, proposedResponse, handler)
        }
        if !wasForwarded {
            completionHandler(proposedResponse)
        }
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didResumeAtOffset fileOffset: Int64,
                    expectedTotalBytes: Int64) {
        startCaptureIfNeeded(for: downloadTask)
        let selector = #selector(URLSessionDownloadDelegate.urlSession(_:downloadTask:didResumeAtOffset:expectedTotalBytes:))
        typealias Function = @convention(c) (AnyObject, Selector, URLSession, URLSessionDownloadTask, Int64, Int64) -> Void
        RunnerObjectiveCMessageDispatcher.sendIfResponds(to: original, selector: selector, as: Function.self) { function in
            function(original as AnyObject, selector, session, downloadTask, fileOffset, expectedTotalBytes)
        }
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        startCaptureIfNeeded(for: downloadTask)
        let selector = #selector(URLSessionDownloadDelegate.urlSession(_:downloadTask:didWriteData:totalBytesWritten:totalBytesExpectedToWrite:))
        typealias Function = @convention(c) (AnyObject, Selector, URLSession, URLSessionDownloadTask, Int64, Int64, Int64) -> Void
        RunnerObjectiveCMessageDispatcher.sendIfResponds(to: original, selector: selector, as: Function.self) { function in
            function(original as AnyObject, selector, session, downloadTask, bytesWritten, totalBytesWritten, totalBytesExpectedToWrite)
        }
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let selector = #selector(URLSessionDownloadDelegate.urlSession(_:downloadTask:didFinishDownloadingTo:))
        typealias Function = @convention(c) (AnyObject, Selector, URLSession, URLSessionDownloadTask, URL) -> Void
        RunnerObjectiveCMessageDispatcher.sendIfResponds(to: original, selector: selector, as: Function.self) { function in
            function(original as AnyObject, selector, session, downloadTask, location)
        }
        finishCapture(for: downloadTask, error: nil, downloadedFileURL: location)
    }

    private func startCaptureIfNeeded(for task: URLSessionTask) {
        guard let request = task.originalRequest ?? task.currentRequest,
              RunnerNetworkCapture.shouldCollect(request) else { return }

        lock.lock()
        if states[task.taskIdentifier] == nil {
            let state = CaptureState(startedAt: task.runnerCaptureResumedAt ?? task.runnerCaptureStartedAt ?? Date())
            if let bodySize = task.runnerCaptureRequestBodySize {
                state.requestBodySize = bodySize
                state.requestBodyData = task.runnerCaptureRequestBodyData ?? Data()
            } else if let body = RunnerCaptureBuilder.extractRequestBodyData(from: request) {
                state.requestBodySize = body.count
                state.requestBodyData = body
            } else if request.httpBodyStream != nil || (request as NSURLRequest).httpBodyStream != nil {
                state.requestBodySize = Int(request.value(forHTTPHeaderField: "Content-Length") ?? "0") ?? 0
                state.requestBodyUnavailableReason = "httpBodyStream"
            }
            states[task.taskIdentifier] = state
        }
        lock.unlock()
    }

    private func updateCapture(for task: URLSessionTask, _ update: (CaptureState) -> Void) {
        lock.lock()
        if let state = states[task.taskIdentifier] {
            update(state)
        }
        lock.unlock()
    }

    private func appendResponseData(_ data: Data, for task: URLSessionTask) {
        startCaptureIfNeeded(for: task)
        updateCapture(for: task) { state in
            state.responseBodySize += data.count
            state.data.append(data.prefix(max(0, 512 * 1024 - state.data.count)))
        }
    }

    private func cacheRequestBodyIfNeeded(for task: URLSessionTask) {
        startCaptureIfNeeded(for: task)
        updateCapture(for: task) { state in
            guard state.requestBodyData.isEmpty,
                  let request = task.originalRequest ?? task.currentRequest else { return }
            if let bodySize = task.runnerCaptureRequestBodySize {
                state.requestBodySize = bodySize
                state.requestBodyData = task.runnerCaptureRequestBodyData ?? Data()
                return
            }
            guard let body = request.httpBody, !body.isEmpty else { return }
            state.requestBodySize = body.count
            state.requestBodyData = body
        }
    }

    private func finishCapture(for task: URLSessionTask, error: Error?, downloadedFileURL: URL?) {
        let key = task.taskIdentifier
        lock.lock()
        let state = states.removeValue(forKey: key)
        lock.unlock()

        guard let request = task.originalRequest ?? task.currentRequest,
              RunnerNetworkCapture.shouldCollect(request) else { return }

        let fallbackEndedAt = Date()
        let timing = RunnerURLSessionInjector.resolveTiming(
            metrics: state?.metrics,
            task: task,
            fallbackStartedAt: state?.startedAt,
            fallbackEndedAt: fallbackEndedAt
        )
        task.runnerCaptureMetrics = nil
        let responseData: Data?
        let responseBodySize: Int?
        if let downloadedFileURL {
            responseData = RunnerURLSessionInjector.fileBodyPreviewData(at: downloadedFileURL)
            responseBodySize = RunnerURLSessionInjector.fileSize(at: downloadedFileURL) ?? responseData?.count
        } else {
            responseData = state?.data.isEmpty == false ? state?.data : nil
            responseBodySize = state.map { max($0.responseBodySize, responseData?.count ?? 0) }
        }
        let requestBodyData = state?.requestBodyData.isEmpty == false ? state?.requestBodyData : nil
        let requestBodySize = state.map { max($0.requestBodySize, requestBodyData?.count ?? 0) }

        RunnerNetworkCapture.record(
            request: request,
            task: task,
            requestBodyData: requestBodyData,
            requestBodySize: requestBodySize,
            requestBodyUnavailableReason: state?.requestBodyUnavailableReason,
            response: state?.response ?? task.response,
            data: responseData,
            responseBodySize: responseBodySize,
            error: error,
            startedAt: timing.startedAt,
            endedAt: timing.endedAt,
            networkTiming: timing.details,
            captureSource: "delegate"
        )
    }
}
