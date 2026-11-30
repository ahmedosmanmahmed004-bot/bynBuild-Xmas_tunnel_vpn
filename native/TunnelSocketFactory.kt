package com.xmas.xmas_vpn

import com.jcraft.jsch.SocketFactory
import org.json.JSONObject
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.security.SecureRandom
import java.security.cert.X509Certificate
import javax.net.ssl.SNIHostName
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket
import javax.net.ssl.TrustManager
import javax.net.ssl.X509TrustManager

/** mode: 0 = SSH مباشر, 1 = SSH + Payload (HTTP), 2 = SSH + SSL/SNI */
class TunnelSocketFactory(
    private val c: JSONObject,
    private val log: (String) -> Unit
) : SocketFactory {

    override fun createSocket(host: String, port: Int): Socket {
        val mode = c.optInt("mode", 0)
        val proxyHost = c.optString("proxyHost").trim()
        val proxyPort = c.optInt("proxyPort", 0)
        val useProxy = mode != 0 && proxyHost.isNotEmpty()
        val th = if (useProxy) proxyHost else host
        val tp = if (useProxy && proxyPort > 0) proxyPort else port

        log("الاتصال بـ $th:$tp")
        var s = Socket()
        s.tcpNoDelay = true
        s.keepAlive = true
        s.connect(InetSocketAddress(th, tp), 15000)

        if (mode == 2) {
            val tm = arrayOf<TrustManager>(object : X509TrustManager {
                override fun checkClientTrusted(chain: Array<X509Certificate>?, authType: String?) {}
                override fun checkServerTrusted(chain: Array<X509Certificate>?, authType: String?) {}
                override fun getAcceptedIssuers(): Array<X509Certificate> = arrayOf()
            })
            val ctx = SSLContext.getInstance("TLS")
            ctx.init(null, tm, SecureRandom())
            val sni = c.optString("sni").trim().ifEmpty { host }
            val ss = ctx.socketFactory.createSocket(s, sni, tp, true) as SSLSocket
            val p = ss.sslParameters
            p.serverNames = listOf(SNIHostName(sni))
            ss.sslParameters = p
            ss.soTimeout = 15000
            ss.startHandshake()
            ss.soTimeout = 0
            log("تم SSL/TLS (SNI: $sni)")
            s = ss
        } else if (mode == 1) {
            var payload = c.optString("payload")
            if (payload.isBlank()) payload = "GET / HTTP/1.1[crlf]Host: [host][crlf]Upgrade: websocket[crlf][crlf]"
            val data = format(payload, host, port)
            val out = s.getOutputStream()
            out.write(data.toByteArray(Charsets.ISO_8859_1))
            out.flush()
            log("تم إرسال الـ Payload")
            s.soTimeout = 15000
            val inp = s.getInputStream()
            val sb = StringBuilder()
            while (true) {
                val b = inp.read()
                if (b < 0) throw IOException("السيرفر أغلق الاتصال بعد الـ Payload")
                sb.append(b.toChar())
                if (sb.endsWith("\r\n\r\n") || sb.length > 16384) break
            }
            s.soTimeout = 0
            val first = sb.lineSequence().firstOrNull()?.trim().orEmpty()
            log("الرد: $first")
            val code = first.split(" ").getOrNull(1)?.toIntOrNull()
            if (code == null || !(code == 101 || code in 200..299)) {
                throw IOException("رد غير مقبول من البروكسي: $first")
            }
        }
        return s
    }

    private fun format(p: String, host: String, port: Int): String =
        p.replace("[crlf]", "\r\n").replace("[cr]", "\r").replace("[lf]", "\n")
            .replace("\\r", "\r").replace("\\n", "\n")
            .replace("[host_port]", "$host:$port")
            .replace("[host]", host).replace("[port]", port.toString())

    @Throws(IOException::class)
    override fun getInputStream(socket: Socket): InputStream = socket.getInputStream()

    @Throws(IOException::class)
    override fun getOutputStream(socket: Socket): OutputStream = socket.getOutputStream()
}
