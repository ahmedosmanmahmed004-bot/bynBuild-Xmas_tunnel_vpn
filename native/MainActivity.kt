package com.xmas.xmas_vpn

import android.content.Intent
import android.net.VpnService
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var sink: EventChannel.EventSink? = null
    private var pending: String? = null

    private fun emit(state: String, msg: String) {
        runOnUiThread { sink?.success(mapOf("state" to state, "msg" to msg)) }
    }

    private fun launch() {
        val cfg = pending ?: return
        pending = null
        val i = Intent(this, XmasVpnService::class.java)
        i.putExtra("cfg", cfg)
        startService(i)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val bm = flutterEngine.dartExecutor.binaryMessenger

        MethodChannel(bm, "xmas/vpn").setMethodCallHandler { call, result ->
            when (call.method) {
                "connect" -> {
                    pending = call.arguments as String
                    val i = VpnService.prepare(this)
                    if (i != null) startActivityForResult(i, 77) else launch()
                    result.success(null)
                }
                "disconnect" -> {
                    val i = Intent(this, XmasVpnService::class.java)
                    i.action = "stop"
                    startService(i)
                    result.success(null)
                }
                "isRunning" -> result.success(XmasVpnService.running)
                else -> result.notImplemented()
            }
        }

        EventChannel(bm, "xmas/events").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(args: Any?, s: EventChannel.EventSink?) {
                sink = s
                XmasVpnService.listener = { st, m -> emit(st, m) }
            }

            override fun onCancel(args: Any?) {
                sink = null
                XmasVpnService.listener = null
            }
        })
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == 77) {
            if (resultCode == RESULT_OK) launch()
            else emit("error", "تم رفض إذن VPN")
        } else {
            super.onActivityResult(requestCode, resultCode, data)
        }
    }
}
