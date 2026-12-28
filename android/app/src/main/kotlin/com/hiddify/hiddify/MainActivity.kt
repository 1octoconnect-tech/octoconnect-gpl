package com.hiddify.hiddify

import android.annotation.SuppressLint
import android.content.Intent
import android.Manifest
import android.content.pm.PackageManager
import android.content.Context
import android.net.VpnService
import android.os.Build
import android.util.Log
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.lifecycle.MutableLiveData
import androidx.lifecycle.Observer
import androidx.lifecycle.lifecycleScope
import com.hiddify.hiddify.bg.ServiceConnection
import com.hiddify.hiddify.bg.ServiceNotification
import com.hiddify.hiddify.constant.Alert
import com.hiddify.hiddify.constant.ServiceMode
import com.hiddify.hiddify.constant.Status
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.EventChannel
import com.hiddify.hiddify.bg.BoxService
import com.hiddify.core.api.v2.hcore.CoreClient
import com.hiddify.core.api.v2.hcore.SelectOutboundRequest
import com.hiddify.core.api.v2.hcore.StartRequest
import com.hiddify.hiddify.utils.GrpcClientProvider
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.LinkedList

@Volatile private var memPeakMB = 0.0

class MainActivity : FlutterFragmentActivity(), ServiceConnection.Callback {
    companion object {
        private const val TAG = "ANDROID/MyActivity"
        lateinit var instance: MainActivity

        const val VPN_PERMISSION_REQUEST_CODE = 1001
        const val NOTIFICATION_PERMISSION_REQUEST_CODE = 1010
    }

    private val connection = ServiceConnection(this, this)

    val logList = LinkedList<String>()
    var logCallback: ((Boolean) -> Unit)? = null
    val serviceStatus = MutableLiveData(Status.Stopped)
    val serviceAlerts = MutableLiveData<ServiceEvent?>(null)

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        instance = this
        reconnect()
        flutterEngine.plugins.add(MethodHandler(lifecycleScope))
        flutterEngine.plugins.add(PlatformSettingsHandler())
        flutterEngine.plugins.add(EventHandler())
        flutterEngine.plugins.add(LogHandler())
        setupOctoBridge(flutterEngine)

    }

    fun reconnect() {
        connection.reconnect()
    }

    @SuppressLint("NewApi")
    fun startService() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && !ServiceNotification.checkPermission()) {
            notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
            return
        }
        startService0()
    }

    private fun startService0() {
        lifecycleScope.launch(Dispatchers.IO) {
            if (Settings.rebuildServiceMode()) {
                connection.reconnect()
            }
            if (Settings.serviceMode == ServiceMode.VPN) {
                if (prepare()) {
                    return@launch
                }
            }
            val intent = Intent(Application.application, Settings.serviceClass())
            withContext(Dispatchers.Main) {
                ContextCompat.startForegroundService(this@MainActivity, intent)
            }
            Settings.startedByUser = true
        }
    }

    private suspend fun prepare() = withContext(Dispatchers.Main) {
        try {
            val intent = VpnService.prepare(this@MainActivity)
            if (intent != null) {
                prepareLauncher.launch(intent)
                true
            } else {
                false
            }
        } catch (e: Exception) {
            onServiceAlert(Alert.RequestVPNPermission, e.message)
            true
        }
    }
    private val notificationPermissionLauncher =
        registerForActivityResult(
            ActivityResultContracts.RequestPermission(),
        ) { isGranted ->
            if (Settings.dynamicNotification && !isGranted) {
                onServiceAlert(Alert.RequestNotificationPermission, null)
            } else {
                startService0()
            }
        }

    private val prepareLauncher =
        registerForActivityResult(
            ActivityResultContracts.StartActivityForResult(),
        ) { result ->
            if (result.resultCode == RESULT_OK) {
                startService0()
            } else {
                onServiceAlert(Alert.RequestVPNPermission, null)
            }
        }

    override fun onServiceStatusChanged(status: Status) {
        serviceStatus.postValue(status)
        emitOctoStatus(status)
    }

    private var octoStatusSink: EventChannel.EventSink? = null
    private var octoStatusObserver: Observer<Status>? = null

    private fun iconBase64(info: android.content.pm.ApplicationInfo): String? {
        return try {
            val d = packageManager.getApplicationIcon(info)
            val size = 96
            val bmp = android.graphics.Bitmap.createBitmap(
                size, size, android.graphics.Bitmap.Config.ARGB_8888
            )
            val canvas = android.graphics.Canvas(bmp)
            d.setBounds(0, 0, size, size)
            d.draw(canvas)
            val out = java.io.ByteArrayOutputStream()
            bmp.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, out)
            bmp.recycle()
            android.util.Base64.encodeToString(out.toByteArray(), android.util.Base64.NO_WRAP)
        } catch (_: Exception) {
            null
        }
    }

    private fun networkFingerprint(): String? {
        return try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as android.net.ConnectivityManager
            val wifi = cm.allNetworks.firstOrNull { n ->
                val c = cm.getNetworkCapabilities(n) ?: return@firstOrNull false
                c.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI) &&
                    !c.hasTransport(android.net.NetworkCapabilities.TRANSPORT_VPN)
            } ?: return null
            val lp = cm.getLinkProperties(wifi) ?: return null
            val parts = sortedSetOf<String>()
            lp.linkAddresses.forEach { la ->
                subnetOf(la.address, la.prefixLength)?.let { parts += "n:$it/${la.prefixLength}" }
            }
            lp.routes.forEach { r ->
                if (r.hasGateway()) r.gateway?.hostAddress?.let { parts += "g:$it" }
            }
            lp.dnsServers.forEach { d -> d.hostAddress?.let { parts += "d:$it" } }
            if (parts.isEmpty()) null else sha256(parts.joinToString("|"))
        } catch (_: Exception) {
            null
        }
    }

    private fun subnetOf(addr: java.net.InetAddress, prefix: Int): String? {
        return try {
            val bytes = addr.address.copyOf()
            for (i in bytes.indices) {
                val bitsLeft = prefix - i * 8
                bytes[i] = when {
                    bitsLeft >= 8 -> bytes[i]
                    bitsLeft <= 0 -> 0
                    else -> (bytes[i].toInt() and (0xFF shl (8 - bitsLeft))).toByte()
                }
            }
            java.net.InetAddress.getByAddress(bytes).hostAddress
        } catch (_: Exception) {
            null
        }
    }

    private fun sha256(v: String): String {
        val d = java.security.MessageDigest.getInstance("SHA-256").digest(v.toByteArray())
        return d.joinToString("") { "%02x".format(it) }.substring(0, 16)
    }

    private fun setupOctoBridge(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.app.octovpn/singbox")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setup" -> {
                        Settings.baseDir = filesDir.path
                        Settings.workingDir = filesDir.path
                        Settings.tempDir = cacheDir.path
                        result.success(null)
                    }
                    "networkFingerprint" -> result.success(networkFingerprint())
                    "processMemory" -> {

                        lifecycleScope.launch(Dispatchers.IO) {
                            val mi = android.os.Debug.MemoryInfo()
                            android.os.Debug.getMemoryInfo(mi)
                            val mb = mi.totalPss / 1024.0
                            if (mb > memPeakMB) memPeakMB = mb
                            withContext(Dispatchers.Main) {
                                result.success(mapOf("mb" to mb, "peak" to memPeakMB))
                            }
                        }
                    }
                    "requestPermission" -> {

                        result.success(true)
                    }
                    "start" -> {
                        memPeakMB = 0.0
                        val config = call.argument<String>("config") ?: ""
                        lifecycleScope.launch(Dispatchers.IO) {

                            var waited = 0L
                            while (BoxService.stopping && waited < 8000L) {
                                delay(100L)
                                waited += 100L
                            }
                            val note = when {
                                BoxService.stopping -> "остановка не закончилась за 8 с — стартуем всё равно"
                                waited > 0 -> "ждали остановку $waited мс (${BoxService.lastStopNote})"
                                else -> ""
                            }
                            try {
                                val f = File(filesDir, "octo-config.json")
                                f.writeText(config)
                                Settings.activeConfigPath = f.path
                                Settings.activeProfileName = "octo"
                                Settings.serviceMode = ServiceMode.VPN
                                Settings.startCoreAfterStartingService = true
                                withContext(Dispatchers.Main) {
                                    startService()
                                    result.success(note)
                                }
                            } catch (e: Exception) {
                                withContext(Dispatchers.Main) {
                                    result.error("start_failed", e.message, null)
                                }
                            }
                        }
                    }
                    "stop" -> {

                        if (BoxService.isRunning) BoxService.stopping = true
                        BoxService.stop("приложение: " + (call.argument<String>("reason") ?: "без причины"))
                        result.success(null)
                    }
                    "coreNotes" -> {
                        result.success("остановка: ${BoxService.lastStopNote.ifEmpty { "—" }}; " +
                                "старт: ${BoxService.lastStartNote.ifEmpty { "—" }}")
                    }
                    "selectOutbound" -> {
                        val group = call.argument<String>("group") ?: ""
                        val tag = call.argument<String>("tag") ?: ""
                        lifecycleScope.launch(Dispatchers.IO) {
                            try {
                                GrpcClientProvider.grpcClient.create(CoreClient::class)
                                    .SelectOutbound()
                                    .execute(SelectOutboundRequest(group_tag = group, outbound_tag = tag))
                            } catch (_: Exception) {}
                        }
                        result.success(null)
                    }
                    "reconnect" -> {

                        val cfg = call.argument<String>("config")
                        lifecycleScope.launch(Dispatchers.IO) {
                            var ok = false
                            try {
                                val f = File(filesDir, "octo-config.json")
                                if (!cfg.isNullOrEmpty()) f.writeText(cfg)
                                val content = f.readText()
                                GrpcClientProvider.grpcClient.create(CoreClient::class)
                                    .Restart()
                                    .execute(StartRequest(config_content = content, enable_raw_config = true))
                                ok = true
                            } catch (e: Exception) {
                                Log.w("MainActivity", "мягкий перезапуск не удался", e)
                            }
                            withContext(Dispatchers.Main) { result.success(ok) }
                        }
                    }
                    "openVpnSettings" -> {

                        try {
                            val intent = Intent("android.settings.VPN_SETTINGS")
                            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(intent)
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("open_vpn_settings_failed", e.message, null)
                        }
                    }
                    "killSwitchStatus" -> {

                        try {
                            val cr = contentResolver
                            val app = android.provider.Settings.Secure
                                .getString(cr, "always_on_vpn_app")
                            val lockdown = android.provider.Settings.Secure
                                .getInt(cr, "always_on_vpn_lockdown", 0)
                            result.success(app == packageName && lockdown == 1)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }
                    "installedApps" -> {

                        val withSystem = call.argument<Boolean>("system") ?: false
                        lifecycleScope.launch(Dispatchers.IO) {
                            val out = ArrayList<Map<String, Any?>>()
                            try {
                                val pm = packageManager
                                val packages = pm.getInstalledPackages(
                                    android.content.pm.PackageManager.GET_PERMISSIONS
                                )
                                for (p in packages) {
                                    val info = p.applicationInfo ?: continue
                                    if (p.packageName == packageName) continue
                                    val isSystem = (info.flags and
                                        android.content.pm.ApplicationInfo.FLAG_SYSTEM) != 0
                                    if (isSystem && !withSystem) continue
                                    val perms = p.requestedPermissions
                                    val hasNet = perms != null &&
                                        perms.contains(android.Manifest.permission.INTERNET)
                                    if (!hasNet) continue
                                    out.add(
                                        mapOf(
                                            "package" to p.packageName,
                                            "name" to pm.getApplicationLabel(info).toString(),
                                            "system" to isSystem,
                                            "icon" to iconBase64(info)
                                        )
                                    )
                                }
                            } catch (e: Exception) {
                                Log.w("MainActivity", "список приложений не собрался", e)
                            }
                            withContext(Dispatchers.Main) { result.success(out) }
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "com.app.octovpn/singbox/status")
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    octoStatusSink = events

                    octoStatusObserver?.let { serviceStatus.removeObserver(it) }
                    val obs = Observer<Status> { emitOctoStatus(it) }
                    octoStatusObserver = obs
                    serviceStatus.observeForever(obs)
                }
                override fun onCancel(arguments: Any?) {
                    octoStatusSink = null
                    octoStatusObserver?.let { serviceStatus.removeObserver(it) }
                    octoStatusObserver = null
                }
            })

        ServiceNotification.onStats = { up, down, currentOutbound ->
            runOnUiThread {

                if (serviceStatus.value == Status.Started) {
                    octoStatusSink?.success(
                        mapOf(
                            "state" to "CONNECTED",
                            "duration" to "",
                            "downloadSpeed" to down.toInt(),
                            "uploadSpeed" to up.toInt(),
                            "currentOutbound" to currentOutbound,
                            "delays" to ServiceNotification.lastDelays,
                        )
                    )
                }
            }
        }
    }

    private fun emitOctoStatus(status: Status) {
        val state = when (status) {
            Status.Started -> "CONNECTED"
            Status.Starting -> "CONNECTING"
            Status.Stopping -> "DISCONNECTING"
            else -> "DISCONNECTED"
        }
        runOnUiThread {
            octoStatusSink?.success(
                mapOf(
                    "state" to state,
                    "duration" to "00:00:00",
                    "downloadSpeed" to 0,
                    "uploadSpeed" to 0,
                )
            )
        }
    }

    override fun onServiceAlert(type: Alert, message: String?) {
        serviceAlerts.postValue(ServiceEvent(Status.Stopped, type, message))
    }

    override fun onResume() {
        super.onResume()

        ServiceNotification.activeInstance?.resumeListening()
    }

    override fun onDestroy() {
        connection.disconnect()
        super.onDestroy()
    }

    @SuppressLint("NewApi")
    private fun grantNotificationPermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                NOTIFICATION_PERMISSION_REQUEST_CODE
            )
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        if (requestCode == NOTIFICATION_PERMISSION_REQUEST_CODE) {
            if (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
                startService()
            } else onServiceAlert(Alert.RequestNotificationPermission, null)
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == VPN_PERMISSION_REQUEST_CODE) {
            if (resultCode == RESULT_OK) startService()
            else onServiceAlert(Alert.RequestVPNPermission, null)
        } else if (requestCode == NOTIFICATION_PERMISSION_REQUEST_CODE) {
            if (resultCode == RESULT_OK) startService()
            else onServiceAlert(Alert.RequestNotificationPermission, null)
        }
    }
}
