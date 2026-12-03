// Adapted from Tailo v2.1.0 / AnywhereKit; internal development use only. See SDK/NOTICE.md.
//
//  RunnerCaptureBuilder.swift
//  RunnerCaptureKit
//
//  移植自 AnywhereKit v1.0.15 AnywhereNetworkCaptureBuilder.swift（jinchengll, 2026/5/15），
//  只保留请求/响应/错误的采集与 Header 脱敏，Web 批量上报体已删除。
//

import Foundation

enum RunnerCaptureBuilder {
    static func captureRequest(_ request: URLRequest,
                               id: String = UUID().uuidString,
                               timestamp: Int64 = currentMilliseconds(),
                               options: RunnerCaptureOptions,
                               requestBodyData: Data? = nil,
                               requestBodySize: Int? = nil,
                               bodyUnavailableReason: String? = nil) -> RunnerCapturedRequest {
        let headers = capturedRequestHeaders(for: request, options: options)
        let resolvedBodyData = requestBodyData ?? extractRequestBodyData(from: request)
        let unavailableReason = bodyUnavailableReason ?? {
            if resolvedBodyData == nil,
               request.httpBodyStream != nil || (request as NSURLRequest).httpBodyStream != nil {
                return "httpBodyStream"
            }
            return nil
        }()
        let resolvedBodySize = requestBodySize ?? resolvedBodyData?.count ?? (unavailableReason == nil ? 0 : contentLength(from: headers))
        let capturedBodySize = min(resolvedBodyData?.count ?? 0, 512 * 1024)
        return RunnerCapturedRequest(
            id: id,
            url: request.url?.absoluteString ?? "",
            method: request.httpMethod ?? "GET",
            headers: headers,
            bodyData: resolvedBodyData.map { Data($0.prefix(512 * 1024)) },
            bodySize: resolvedBodySize,
            capturedBodySize: capturedBodySize,
            bodyTruncated: resolvedBodySize > capturedBodySize,
            bodyUnavailableReason: unavailableReason,
            timestamp: timestamp
        )
    }

    static func captureResponse(_ response: HTTPURLResponse,
                                data: Data?,
                                bodySize: Int? = nil,
                                durationMs: Int64,
                                options: RunnerCaptureOptions) -> RunnerCapturedResponse {
        let headers = sanitizeHeaders(response.allHeaderFields, options: options)
        let contentType = headerValue("Content-Type", in: headers) ?? response.mimeType
        let resolvedBodySize = bodySize ?? data?.count ?? contentLength(from: headers)
        let capturedBodySize = min(data?.count ?? 0, 512 * 1024)
        return RunnerCapturedResponse(
            statusCode: response.statusCode,
            headers: headers,
            bodyData: data.map { Data($0.prefix(512 * 1024)) },
            bodySize: resolvedBodySize,
            capturedBodySize: capturedBodySize,
            bodyTruncated: resolvedBodySize > capturedBodySize,
            mimeType: contentType,
            durationMs: durationMs
        )
    }

    static func captureError(_ error: Error) -> RunnerCapturedError {
        let nsError = error as NSError
        return RunnerCapturedError(
            domain: nsError.domain,
            code: nsError.code,
            message: nsError.localizedDescription
        )
    }

    static func currentMilliseconds() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    static func extractRequestBodyData(from request: URLRequest) -> Data? {
        if let httpBody = request.httpBody, !httpBody.isEmpty {
            return httpBody
        }
        if let httpBody = (request as NSURLRequest).httpBody, !httpBody.isEmpty {
            return httpBody
        }
        return nil
    }

    private static func capturedRequestHeaders(for request: URLRequest,
                                               options: RunnerCaptureOptions) -> [String: String] {
        var headers = sanitizeHeaders(request.allHTTPHeaderFields ?? [:], options: options)
        mergeHeader("Content-Type", from: request, into: &headers)
        return headers
    }

    private static func mergeHeader(_ name: String,
                                    from request: URLRequest,
                                    into headers: inout [String: String]) {
        guard headerValue(name, in: headers) == nil,
              let value = request.value(forHTTPHeaderField: name) else {
            return
        }
        headers[name] = value
    }

    private static func contentLength(from headers: [String: String]) -> Int {
        guard let value = headerValue("Content-Length", in: headers),
              let length = Int(value) else {
            return 0
        }
        return max(0, length)
    }

    static func headerValue(_ key: String, in headers: [String: String]) -> String? {
        for (headerKey, value) in headers where headerKey.caseInsensitiveCompare(key) == .orderedSame {
            return value
        }
        return nil
    }

    private static func sanitizeHeaders(_ headers: [String: String],
                                        options: RunnerCaptureOptions) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in headers {
            if options.redactedHeaderFields.contains(key.lowercased()) {
                result[key] = "<redacted>"
            } else {
                result[key] = value
            }
        }
        return result
    }

    private static func sanitizeHeaders(_ headers: [AnyHashable: Any],
                                        options: RunnerCaptureOptions) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in headers {
            let keyString = "\(key)"
            if options.redactedHeaderFields.contains(keyString.lowercased()) {
                result[keyString] = "<redacted>"
            } else {
                result[keyString] = "\(value)"
            }
        }
        return result
    }
}
