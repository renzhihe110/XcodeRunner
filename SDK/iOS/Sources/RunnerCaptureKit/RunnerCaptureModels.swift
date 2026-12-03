// Adapted from Tailo v2.1.0 / AnywhereKit; internal development use only. See SDK/NOTICE.md.
//
//  RunnerCaptureModels.swift
//  RunnerCaptureKit
//
//  移植自 AnywhereKit v1.0.15 AnywhereNetworkCapture.swift（jinchengll, 2026/5/15），
//  去掉 Web 上报与 Mock 相关字段。
//

import Foundation

struct RunnerCaptureOptions {
    static let `default` = RunnerCaptureOptions()

    let redactedHeaderFields: Set<String>
    let excludedHosts: Set<String>

    init(redactedHeaderFields: Set<String> = [
            "authorization",
            "cookie",
            "set-cookie",
            "x-api-key",
            "x-auth-token"
         ],
         excludedHosts: Set<String> = []) {
        self.redactedHeaderFields = Set(redactedHeaderFields.map { $0.lowercased() })
        self.excludedHosts = Set(excludedHosts.map { $0.lowercased() })
    }
}

struct RunnerCapturedRequest {
    let id: String
    let url: String
    let method: String
    let headers: [String: String]
    let bodyData: Data?
    let bodySize: Int
    let capturedBodySize: Int
    let bodyTruncated: Bool
    let bodyUnavailableReason: String?
    let timestamp: Int64

    init(id: String,
         url: String,
         method: String,
         headers: [String: String],
         bodyData: Data?,
         bodySize: Int,
         capturedBodySize: Int? = nil,
         bodyTruncated: Bool,
         bodyUnavailableReason: String? = nil,
         timestamp: Int64) {
        self.id = id
        self.url = url
        self.method = method
        self.headers = headers
        self.bodyData = bodyData
        self.bodySize = bodySize
        self.capturedBodySize = capturedBodySize ?? bodyData?.count ?? 0
        self.bodyTruncated = bodyTruncated
        self.bodyUnavailableReason = bodyUnavailableReason
        self.timestamp = timestamp
    }
}

struct RunnerCapturedResponse {
    let statusCode: Int
    let headers: [String: String]
    let bodyData: Data?
    let bodySize: Int
    let capturedBodySize: Int
    let bodyTruncated: Bool
    let mimeType: String?
    let durationMs: Int64

    init(statusCode: Int,
         headers: [String: String],
         bodyData: Data?,
         bodySize: Int,
         capturedBodySize: Int? = nil,
         bodyTruncated: Bool,
         mimeType: String?,
         durationMs: Int64) {
        self.statusCode = statusCode
        self.headers = headers
        self.bodyData = bodyData
        self.bodySize = bodySize
        self.capturedBodySize = capturedBodySize ?? bodyData?.count ?? 0
        self.bodyTruncated = bodyTruncated
        self.mimeType = mimeType
        self.durationMs = durationMs
    }
}

struct RunnerCapturedError {
    let domain: String
    let code: Int
    let message: String
}

/// 网络请求各阶段耗时（毫秒），来源于 `URLSessionTaskMetrics.transactionMetrics`，多个 transaction 累加。
struct RunnerCapturedTiming {
    let dnsMs: Int64?
    let connectMs: Int64?
    let tlsMs: Int64?
    let requestSendMs: Int64?
    let waitingMs: Int64?
    let responseReceiveMs: Int64?

    var hasMeasurements: Bool {
        dnsMs != nil
            || connectMs != nil
            || tlsMs != nil
            || requestSendMs != nil
            || waitingMs != nil
            || responseReceiveMs != nil
    }
}

struct RunnerCapturedEvent {
    let request: RunnerCapturedRequest
    let response: RunnerCapturedResponse?
    let error: RunnerCapturedError?
    let endTime: Int64?
    let durationMs: Int64?
    let timing: RunnerCapturedTiming?
    let captureSource: String

    init(request: RunnerCapturedRequest,
         response: RunnerCapturedResponse?,
         error: RunnerCapturedError?,
         endTime: Int64? = nil,
         durationMs: Int64? = nil,
         timing: RunnerCapturedTiming? = nil,
         captureSource: String = "delegate") {
        self.request = request
        self.response = response
        self.error = error
        self.endTime = endTime
        self.durationMs = durationMs
        self.timing = timing
        self.captureSource = captureSource
    }
}

protocol RunnerCaptureSink: AnyObject {
    func began(_ request: RunnerCapturedRequest)
    func send(_ event: RunnerCapturedEvent)
}
