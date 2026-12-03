package com.xcoderunner.capture

import android.os.SystemClock
import android.util.Base64
import okhttp3.Headers
import okhttp3.Interceptor
import okhttp3.MediaType
import okhttp3.RequestBody
import okhttp3.Response
import okhttp3.ResponseBody
import okio.Buffer
import okio.BufferedSink
import okio.BufferedSource
import okio.ForwardingSink
import okio.ForwardingSource
import okio.buffer
import org.json.JSONObject
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean

/** 旁路复制实际读写字节，避免重复执行 RequestBody.writeTo 或提前消费响应。 */
internal class RunnerCaptureInterceptor(private val publish: (JSONObject) -> Unit) : Interceptor {
    companion object {
        private const val LIMIT = 512L * 1024
        private val hidden = setOf("authorization", "cookie", "set-cookie", "x-api-key", "x-auth-token")

        private fun headers(value: Headers): JSONObject {
            val result = JSONObject()
            for (name in value.names()) {
                result.put(name, if (name.lowercase() in hidden) "<redacted>" else value.values(name).joinToString(", "))
            }
            return result
        }
    }

    override fun intercept(chain: Interceptor.Chain): Response {
        if (!RunnerCapture.connected()) {
            return chain.proceed(chain.request())
        }
        val original = chain.request()
        val id = UUID.randomUUID().toString()
        val start = SystemClock.elapsedRealtime()
        val timestamp = System.currentTimeMillis() / 1000.0
        val requestPreview = Buffer()
        var requestSize = 0L
        val body = original.body
        val skipRequestBody = body?.isDuplex() == true || body?.isOneShot() == true

        fun requestEvent() {
            val value = JSONObject().put("id", id).put("url", original.url.toString()).put("method", original.method).put("headers", headers(original.headers)).put("timestamp", timestamp).put("bodySize", requestSize).put("truncated", requestSize > LIMIT)
            if (requestPreview.size > 0) {
                value.put("body", Base64.encodeToString(requestPreview.clone().readByteArray(), Base64.NO_WRAP))
            }
            if (skipRequestBody) {
                value.put("note", "one-shot / duplex 请求正文未采集")
            }
            publish(JSONObject().put("type", "network_request").put("network_request", value))
        }
        requestEvent()
        val request = if (body != null && !skipRequestBody) {
            original.newBuilder().method(original.method, object : RequestBody() {
                override fun contentType(): MediaType? = body.contentType()
                override fun contentLength(): Long = body.contentLength()
                override fun writeTo(sink: BufferedSink) {
                    val tee = object : ForwardingSink(sink) {
                        override fun write(source: Buffer, byteCount: Long) {
                            val count = minOf(byteCount, LIMIT - requestPreview.size)
                            if (count > 0) {
                                source.copyTo(requestPreview, 0, count)
                            }
                            requestSize += byteCount
                            super.write(source, byteCount)
                        }
                    }.buffer()
                    body.writeTo(tee)
                    tee.flush()
                    requestEvent()
                }
            }).build()
        } else {
            original
        }
        val finished = AtomicBoolean(false)
        fun finish(response: Response?, preview: Buffer, size: Long, error: Throwable?, note: String?) {
            if (!finished.compareAndSet(false, true)) {
                return
            }
            val value = JSONObject().put("id", id).put("status", response?.code ?: 0).put("headers", response?.let { headers(it.headers) } ?: JSONObject()).put("duration", SystemClock.elapsedRealtime() - start).put("bodySize", size).put("truncated", size > LIMIT)
            if (preview.size > 0) {
                value.put("body", Base64.encodeToString(preview.readByteArray(), Base64.NO_WRAP))
            }
            if (error != null) {
                value.put("error", "${error.javaClass.simpleName}: ${error.message}")
            }
            if (note != null) {
                value.put("note", note)
            }
            publish(JSONObject().put("type", "network_response").put("network_response", value))
        }
        val response = try {
            chain.proceed(request)
        } catch (error: Exception) {
            finish(null, Buffer(), 0, error, null)
            throw error
        }
        val responseBody = response.body
        if (responseBody == null) {
            finish(response, Buffer(), 0, null, null)
            return response
        }
        // 流式响应不等待结束、不主动读取正文，明确标注只收到响应头。
        if (response.header("Content-Type").orEmpty().contains("text/event-stream", ignoreCase = true)) {
            finish(response, Buffer(), 0, null, "流式响应：仅采集响应头")
            return response
        }
        val preview = Buffer()
        var received = 0L
        val source = object : ForwardingSource(responseBody.source()) {
            override fun read(sink: Buffer, byteCount: Long): Long {
                val before = sink.size
                try {
                    val count = super.read(sink, byteCount)
                    if (count > 0) {
                        val keep = minOf(count, LIMIT - preview.size)
                        if (keep > 0) {
                            sink.copyTo(preview, before, keep)
                        }
                        received += count
                    } else if (count == -1L) {
                        finish(response, preview, received, null, null)
                    }
                    return count
                } catch (error: Exception) {
                    finish(response, preview, received, error, null)
                    throw error
                }
            }
            override fun close() {
                try {
                    super.close()
                    finish(response, preview, received, null, "正文已关闭；可能只读取了部分内容")
                } catch (error: Exception) {
                    finish(response, preview, received, error, null)
                    throw error
                }
            }
        }.buffer()
        return response.newBuilder().body(object : ResponseBody() {
            override fun contentType(): MediaType? = responseBody.contentType()
            override fun contentLength(): Long = responseBody.contentLength()
            override fun source(): BufferedSource = source
        }).build()
    }
}
