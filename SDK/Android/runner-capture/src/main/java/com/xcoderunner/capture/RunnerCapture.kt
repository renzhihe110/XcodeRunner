package com.xcoderunner.capture

import android.content.Context
import android.content.pm.ApplicationInfo
import android.os.Process
import okhttp3.Interceptor
import org.json.JSONObject
import java.io.DataInputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.nio.ByteBuffer
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/** 开发包显式启动并向每个 OkHttpClient 添加 interceptor；不依赖宿主注入插件。 */
object RunnerCapture {
    private val started = AtomicBoolean(false)
    @Volatile private var client: Session? = null
    @Volatile private var packageName = ""
    val interceptor: Interceptor = RunnerCaptureInterceptor { publish(it) }

    @JvmStatic
    fun start(context: Context) {
        if (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE == 0) {
            return
        }
        if (!started.compareAndSet(false, true)) {
            return
        }
        packageName = context.packageName
        Thread({ acceptLoop() }, "runner-capture-accept").apply { isDaemon = true }.start()
    }

    internal fun connected(): Boolean = client?.ready == true

    private fun publish(value: JSONObject) {
        val session = client ?: return
        if (session.ready) {
            session.enqueue(value)
        }
    }

    private fun acceptLoop() {
        var server: ServerSocket? = null
        for (port in 49300..49304) {
            try {
                server = ServerSocket(port, 4, InetAddress.getByName("127.0.0.1"))
                break
            } catch (_: Exception) {
                // 多个开发 App 可使用不同候选端口。
            }
        }
        val listener = server ?: return
        while (true) {
            val socket = try {
                listener.accept()
            } catch (_: Exception) {
                return
            }
            // 未通过握手的探测连接不会顶掉正在采集的客户端。
            Thread({ Session(socket).run() }, "runner-capture-handshake").apply { isDaemon = true }.start()
        }
    }

    private class Session(private val socket: Socket) {
        @Volatile var ready = false
        private val closed = AtomicBoolean(false)
        private val outbound = ArrayBlockingQueue<ByteArray>(64)
        private val bytes = AtomicInteger(0)
        private var writer: Thread? = null

        fun enqueue(value: JSONObject) {
            val payload = value.toString().toByteArray(Charsets.UTF_8)
            if (payload.size > 2 * 1024 * 1024) {
                close()
                return
            }
            val frame = ByteBuffer.allocate(payload.size + 4).putInt(payload.size).put(payload).array()
            if (bytes.addAndGet(frame.size) > 8 * 1024 * 1024 || !outbound.offer(frame)) {
                close()
            }
        }

        fun run() {
            try {
                socket.tcpNoDelay = true
                socket.soTimeout = 5000
                val output = socket.getOutputStream()
                val hello = JSONObject().put("type", "hello").put("hello", JSONObject().put("protocolVersion", 1).put("source", "runner-sdk").put("platform", "android").put("bundleID", packageName).put("pid", Process.myPid()))
                enqueue(hello)
                writer = Thread({
                    try {
                        while (!closed.get()) {
                            val frame = outbound.take()
                            output.write(frame)
                            output.flush()
                            bytes.addAndGet(-frame.size)
                        }
                    } catch (_: Exception) {
                        // Socket 断连或队列取消均结束该会话。
                    } finally {
                        close()
                    }
                }, "runner-capture-write").apply {
                    isDaemon = true
                    start()
                }
                val input = DataInputStream(socket.getInputStream())
                while (!closed.get()) {
                    val length = input.readInt()
                    if (length <= 0 || length > 4096) {
                        break
                    }
                    val payload = ByteArray(length)
                    input.readFully(payload)
                    val value = JSONObject(String(payload, Charsets.UTF_8))
                    when (value.optString("type")) {
                        "hello_ack" -> {
                            if (!value.optJSONObject("hello_ack")!!.optBoolean("accepted")) {
                                break
                            }
                            client?.close()
                            client = this
                            ready = true
                            socket.soTimeout = 35000
                        }
                        "ping" -> enqueue(JSONObject().put("type", "pong"))
                    }
                }
            } catch (_: Exception) {
                // 未匹配 App 的探测、超时和设备断开不影响业务请求。
            } finally {
                close()
            }
        }

        private fun close() {
            if (!closed.compareAndSet(false, true)) {
                return
            }
            ready = false
            if (client === this) {
                client = null
            }
            try {
                socket.close()
            } catch (_: Exception) {
                // 已关闭的连接无需再次处理。
            }
            writer?.interrupt()
            outbound.clear()
        }
    }
}
