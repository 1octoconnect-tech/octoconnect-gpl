package com.hiddify.hiddify.bg

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.PowerManager
import android.provider.Settings as SysSettings
import androidx.core.content.ContextCompat
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors

object OctoEvents {
    private val io = Executors.newSingleThreadExecutor { r -> Thread(r, "octo-events").apply { isDaemon = true } }
    private val fmt = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS", Locale.US)
    @Volatile private var started = false

    @Volatile private var lostAllAt = 0L

    fun note(line: String) {
        val ts = synchronized(fmt) { fmt.format(Date()) }
        io.execute {
            runCatching {
                val dir = com.hiddify.hiddify.Application.application.filesDir
                File(dir, "app-events.log").appendText("$ts APP $line\n")
            }
        }
    }

    fun start(ctx: Context) {
        if (started) return
        started = true
        val cm = ctx.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager

        val req = NetworkRequest.Builder()
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .build()
        val seen = HashMap<Network, String>()
        runCatching {
            cm.registerNetworkCallback(req, object : ConnectivityManager.NetworkCallback() {
                override fun onCapabilitiesChanged(n: Network, c: NetworkCapabilities) {
                    val d = describe(c)
                    val prev = synchronized(seen) { seen.put(n, d) }
                    if (prev == null) note("сеть: появилась $d (#$n)")
                    else if (prev != d) note("сеть: #$n теперь $d (было $prev)")
                    val lost = lostAllAt
                    if (lost > 0 && c.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) {
                        lostAllAt = 0L
                        note("сеть: вернулась после ${(System.currentTimeMillis() - lost) / 1000} с без сети")
                    }
                }

                override fun onLost(n: Network) {
                    val prev = synchronized(seen) { seen.remove(n) }
                    val left = synchronized(seen) { seen.size }
                    if (left == 0 && lostAllAt == 0L) lostAllAt = System.currentTimeMillis()
                    note("сеть: пропала ${prev ?: "?"} (#$n); осталось сетей: $left")
                }

                override fun onBlockedStatusChanged(n: Network, blocked: Boolean) {
                    note("сеть: #$n ${if (blocked) "ЗАБЛОКИРОВАНА системой для приложения" else "разблокирована"}")
                }
            })
        }.onFailure { note("сеть: подписка не удалась — ${it.message}") }

        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_AIRPLANE_MODE_CHANGED)
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_SCREEN_OFF)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) addAction(PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED)
            addAction(PowerManager.ACTION_POWER_SAVE_MODE_CHANGED)
        }
        runCatching {
            ContextCompat.registerReceiver(ctx, object : BroadcastReceiver() {
                override fun onReceive(c: Context, i: Intent) {
                    when (i.action) {
                        Intent.ACTION_AIRPLANE_MODE_CHANGED ->
                            note("телефон: режим полёта ${if (i.getBooleanExtra("state", false)) "ВКЛЮЧЁН" else "выключен"}")
                        Intent.ACTION_SCREEN_ON -> note("телефон: экран включён")
                        Intent.ACTION_SCREEN_OFF -> note("телефон: экран выключен")
                        PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                            val pm = c.getSystemService(Context.POWER_SERVICE) as PowerManager
                            note("телефон: ${if (pm.isDeviceIdleMode) "уснул (Doze)" else "вышел из сна (Doze)"}")
                        }
                        PowerManager.ACTION_POWER_SAVE_MODE_CHANGED -> {
                            val pm = c.getSystemService(Context.POWER_SERVICE) as PowerManager
                            note("телефон: экономия энергии ${if (pm.isPowerSaveMode) "включена" else "выключена"}")
                        }
                    }
                }
            }, filter, ContextCompat.RECEIVER_NOT_EXPORTED)
        }.onFailure { note("телефон: подписка на события не удалась — ${it.message}") }

        val airplane = runCatching {
            SysSettings.Global.getInt(ctx.contentResolver, SysSettings.Global.AIRPLANE_MODE_ON, 0) == 1
        }.getOrDefault(false)
        note("процесс приложения запущен; режим полёта ${if (airplane) "ВКЛЮЧЁН" else "выключен"}")
    }

    private fun describe(c: NetworkCapabilities): String {
        val t = when {
            c.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "Wi-Fi"
            c.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "мобильная"
            c.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "Ethernet"
            else -> "другая"
        }
        val ok = if (c.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) "интернет проверен" else "интернет НЕ проверен"
        return "$t, $ok"
    }
}
