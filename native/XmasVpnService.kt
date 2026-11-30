package com.xmas.xmas_vpn

import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.VpnService
import android.os.ParcelFileDescriptor
import com.jcraft.jsch.ChannelDirectTCPIP
import com.jcraft.jsch.JSch
import com.jcraft.jsch.Session
import hev.htproxy.TProxyService
import org.json.JSONObject
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.Executors

class XmasVpnService : VpnService() {

    companion object {
        @Volatile var listener: ((String, String) -> Unit)? = null
        @Volatile var running = false
        private const val SOCKS_PORT = 10808
        fun emit(state: String, msg: String) { listener?.invoke(state, msg) }
    }

    private val pool = Executors.newCachedThreadPool()
    @Volatile private var session: Session? = null
    @Volatile private var socks: ServerSocket? = null
    @Volatile private var tun: ParcelFileDescriptor? = null
    @Volatile private var tunStarted = false
    @Volatile private var cancelled = false
    @Volatile private var active = false

    private fun log(m: String) = emit("log", m)

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == "stop") {
            cancelled = true
            stopAll("disconnected", "تم قطع الاتصال")
            stopSelf()
            return START_NOT_STICKY
        }
        val cfg = intent?.getStringExtra("cfg") ?: return START_NOT_STICKY
        if (active) return START_NOT_STICKY
        active = true
        cancelled = false
        Thread { start(JSONObject(cfg)) }.start()
        return START_NOT_STICKY
    }

    private fun start(c: JSONObject) {
        try {
            emit("connecting", "جاري الاتصال...")
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            if (cm.activeNetwork == null) throw Exception("لا يوجد اتصال بالإنترنت")

            val host = c.getString("host").trim()
            val port = c.optInt("port", 22)
            val user = c.getString("user")

            val jsch = JSch()
            val s = jsch.getSession(user, host, port)
            session = s
            s.setPassword(c.getString("pass"))
            s.setSocketFactory(TunnelSocketFactory(c) { log(it) })
            s.setConfig("StrictHostKeyChecking", "no")
            s.setConfig("PreferredAuthentications", "password,keyboard-interactive")
            s.setConfig("kex", JSch.getConfig("kex") + ",diffie-hellman-group14-sha1")
            s.setConfig("server_host_key", JSch.getConfig("server_host_key") + ",ssh-rsa,ssh-dss")
            s.setServerAliveInterval(10000)
            s.setServerAliveCountMax(3)
            log("بدء جلسة SSH مع $host:$port")
            s.connect(25000)
            if (cancelled) throw Exception("تم الإلغاء")
            log("تم تسجيل الدخول عبر SSH")

            startSocks(s)
            startTun()
            running = true
            emit("connected", "تم الاتصال")
            watchdog(s)
        } catch (e: Throwable) {
            if (!cancelled) {
                val m = e.message ?: e.javaClass.simpleName
                stopAll("error", "فشل الاتصال: $m")
            }
            stopSelf()
        }
    }

    private fun startSocks(s: Session) {
        val ss = ServerSocket(SOCKS_PORT, 128, InetAddress.getByName("127.0.0.1"))
        socks = ss
        pool.execute {
            while (!ss.isClosed) {
                try {
                    val cl = ss.accept()
                    pool.execute { handle(cl, s) }
                } catch (_: Throwable) { break }
            }
        }
    }

    private fun readFully(i: InputStream, b: ByteArray) {
        var n = 0
        while (n < b.size) {
            val r = i.read(b, n, b.size - n)
            if (r < 0) throw java.io.EOFException()
            n += r
        }
    }

    private fun handle(cl: Socket, s: Session) {
        var ch: ChannelDirectTCPIP? = null
        try {
            cl.tcpNoDelay = true
            val ci = cl.getInputStream()
            val co = cl.getOutputStream()
            if (ci.read() != 5) return
            val nm = ci.read()
            readFully(ci, ByteArray(nm))
            co.write(byteArrayOf(5, 0)); co.flush()

            val h = ByteArray(4)
            readFully(ci, h)
            if (h[1].toInt() != 1) { co.write(byteArrayOf(5, 7, 0, 1, 0, 0, 0, 0, 0, 0)); return }
            val host = when (h[3].toInt()) {
                1 -> { val a = ByteArray(4); readFully(ci, a); InetAddress.getByAddress(a).hostAddress!! }
                3 -> { val l = ci.read(); val a = ByteArray(l); readFully(ci, a); String(a, Charsets.ISO_8859_1) }
                4 -> { val a = ByteArray(16); readFully(ci, a); InetAddress.getByAddress(a).hostAddress!! }
                else -> { co.write(byteArrayOf(5, 8, 0, 1, 0, 0, 0, 0, 0, 0)); return }
            }
            val port = (ci.read() shl 8) or ci.read()

            val chan = s.openChannel("direct-tcpip") as ChannelDirectTCPIP
            ch = chan
            chan.setHost(host)
            chan.setPort(port)
            val ri = chan.inputStream
            val ro = chan.outputStream
            try {
                chan.connect(15000)
            } catch (e: Throwable) {
                co.write(byteArrayOf(5, 5, 0, 1, 0, 0, 0, 0, 0, 0)); co.flush(); return
            }
            co.write(byteArrayOf(5, 0, 0, 1, 0, 0, 0, 0, 0, 0)); co.flush()

            pool.execute { pipe(ci, ro) { try { chan.disconnect() } catch (_: Throwable) {} } }
            pipe(ri, co) { }
        } catch (_: Throwable) {
        } finally {
            try { ch?.disconnect() } catch (_: Throwable) {}
            try { cl.close() } catch (_: Throwable) {}
        }
    }

    private fun pipe(i: InputStream, o: OutputStream, done: () -> Unit) {
        try {
            val buf = ByteArray(16384)
            while (true) {
                val n = i.read(buf)
                if (n < 0) break
                o.write(buf, 0, n)
                o.flush()
            }
        } catch (_: Throwable) {
        } finally { done() }
    }

    private fun startTun() {
        val b = Builder()
            .setSession("Xmas VPN")
            .setMtu(1500)
            .addAddress("198.18.0.1", 32)
            .addRoute("0.0.0.0", 0)
            .addDnsServer("198.18.0.2")
        try { b.addDisallowedApplication(packageName) } catch (_: Throwable) {}
        val p = b.establish() ?: throw Exception("تعذّر إنشاء واجهة VPN")
        tun = p

        val conf = File(filesDir, "tproxy.yml")
        conf.writeText(
            """
tunnel:
  mtu: 1500
  ipv4: 198.18.0.1
socks5:
  port: $SOCKS_PORT
  address: 127.0.0.1
mapdns:
  address: 198.18.0.2
  port: 53
  network: 100.64.0.0
  netmask: 255.192.0.0
  cache-size: 10000
""".trimIndent() + "\n"
        )
        TProxyService.TProxyStartService(conf.absolutePath, p.fd)
        tunStarted = true
        log("تم تشغيل النفق")
    }

    private fun watchdog(s: Session) {
        while (running && !cancelled) {
            try { Thread.sleep(3000) } catch (_: InterruptedException) { break }
            if (!s.isConnected) {
                if (!cancelled) stopAll("error", "انقطع اتصال SSH")
                stopSelf()
                return
            }
        }
    }

    @Synchronized
    private fun stopAll(state: String, msg: String) {
        val wasActive = active
        running = false
        active = false
        try { if (tunStarted) TProxyService.TProxyStopService() } catch (_: Throwable) {}
        tunStarted = false
        try { tun?.close() } catch (_: Throwable) {}
        tun = null
        try { socks?.close() } catch (_: Throwable) {}
        socks = null
        try { session?.disconnect() } catch (_: Throwable) {}
        session = null
        if (wasActive || state == "error") emit(state, msg)
    }

    override fun onRevoke() {
        cancelled = true
        stopAll("disconnected", "تم إلغاء إذن VPN")
        super.onRevoke()
    }

    override fun onDestroy() {
        cancelled = true
        stopAll("disconnected", "تم قطع الاتصال")
        pool.shutdownNow()
        super.onDestroy()
    }
}
