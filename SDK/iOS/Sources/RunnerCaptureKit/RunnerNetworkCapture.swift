// Adapted from Tailo v2.1.0 / AnywhereKit; internal development use only. See SDK/NOTICE.md.
//
//  RunnerNetworkCapture.swift
//  RunnerCaptureKit
//
//  移植自 AnywhereKit v1.0.15 AnywhereNetworkCapture.swift（jinchengll, 2026/5/15）。
//  featureStore / Web 远端 sink / Mock / 重启提示全部删除，只保留「是否采集」与「记录并投递」。
//

import Foundation

final class RunnerNetworkCapture {
    private static let stateQueue = DispatchQueue(label: "com.runner.capturekit.networkCapture.state")
    private static var sink: RunnerCaptureSink?
    private static var recordedKey: UInt8 = 0
    private static var requestKey: UInt8 = 0

    // resume 首次发生时发送请求；关联对象让开始与完成使用同一 ID。
    static func begin(request: URLRequest, task: URLSessionTask, body: Data?, bodySize: Int?) {
        guard let sink = sinkSnapshot(), isAllowed(request) else { return }
        stateQueue.sync {
            guard objc_getAssociatedObject(task, &requestKey) == nil else { return }
            let captured = RunnerCaptureBuilder.captureRequest(request, options: .default, requestBodyData: body, requestBodySize: bodySize)
            objc_setAssociatedObject(task, &requestKey, captured.id, .OBJC_ASSOCIATION_COPY_NONATOMIC)
            sink.began(captured)
        }
    }

    private static func requestID(for task: URLSessionTask?) -> String {
        stateQueue.sync {
            guard let task else { return UUID().uuidString }
            return objc_getAssociatedObject(task, &requestKey) as? String ?? UUID().uuidString
        }
    }

    /// sink 为 nil 表示当前不采集，hook 内所有分支都会直接放行原实现。
    static func setSink(_ sink: RunnerCaptureSink?) {
        stateQueue.sync {
            self.sink = sink
        }
    }

    static func shouldCollect(_ request: URLRequest) -> Bool {
        guard sinkSnapshot() != nil else {
            return false
        }
        return isAllowed(request)
    }

    static func record(request: URLRequest,
                       task: URLSessionTask? = nil,
                       requestBodyData: Data? = nil,
                       requestBodySize: Int? = nil,
                       requestBodyUnavailableReason: String? = nil,
                       response: URLResponse?,
                       data: Data?,
                       responseBodySize: Int? = nil,
                       error: Error?,
                       startedAt: Date,
                       endedAt: Date,
                       networkTiming: RunnerCapturedTiming? = nil,
                       captureSource: String = "delegate") {
        guard let sink = sinkSnapshot(), isAllowed(request) else {
            return
        }
        if let task, !claimCapture(for: task) {
            return
        }

        let options = RunnerCaptureOptions.default
        let startTimeMs = Int64(startedAt.timeIntervalSince1970 * 1000)
        let endTimeMs = max(
            startTimeMs,
            Int64(endedAt.timeIntervalSince1970 * 1000)
        )
        let durationMs = endTimeMs - startTimeMs
        let capturedRequest = RunnerCaptureBuilder.captureRequest(
            request,
            id: requestID(for: task),
            timestamp: startTimeMs,
            options: options,
            requestBodyData: requestBodyData,
            requestBodySize: requestBodySize,
            bodyUnavailableReason: requestBodyUnavailableReason
        )
        let capturedResponse = (response as? HTTPURLResponse).map {
            RunnerCaptureBuilder.captureResponse(
                $0,
                data: data,
                bodySize: responseBodySize,
                durationMs: durationMs,
                options: options
            )
        }
        sink.send(RunnerCapturedEvent(
            request: capturedRequest,
            response: capturedResponse,
            error: error.map(RunnerCaptureBuilder.captureError),
            endTime: endTimeMs,
            durationMs: durationMs,
            timing: networkTiming,
            captureSource: captureSource
        ))
    }

    private static func isAllowed(_ request: URLRequest) -> Bool {
        guard let url = request.url,
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme) else {
            return false
        }
        if let host = url.host?.lowercased(),
           RunnerCaptureOptions.default.excludedHosts.contains(host) {
            return false
        }
        return true
    }

    private static func sinkSnapshot() -> RunnerCaptureSink? {
        stateQueue.sync { sink }
    }

    /// 同一个 task 可能被多条 hook 路径（delegate 代理、completionHandler 包装、AF 管理器等）各 record 一次，
    /// 用 associated object 在 task 上打标并在 stateQueue 内原子「读 + 写」，只有首次调用返回 true。
    private static func claimCapture(for task: URLSessionTask) -> Bool {
        stateQueue.sync {
            if objc_getAssociatedObject(task, &recordedKey) != nil {
                return false
            }
            objc_setAssociatedObject(task, &recordedKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            return true
        }
    }
}
