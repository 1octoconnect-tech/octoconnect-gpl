package com.hiddify.hiddify.bg

import com.app.octovpn.R

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.Uri
import android.os.Build
import android.os.IBinder
import android.os.ParcelFileDescriptor
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import androidx.annotation.RequiresApi
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import androidx.lifecycle.MutableLiveData
import com.hiddify.hiddify.Application
import com.hiddify.hiddify.Settings
import com.hiddify.hiddify.constant.Action
import com.hiddify.hiddify.constant.Alert
import com.hiddify.hiddify.constant.Status
import com.hiddify.core.mobile.SetupOptions

import go.Seq
import com.hiddify.core.libbox.Libbox
import com.hiddify.core.mobile.Mobile
import com.hiddify.core.api.v2.hcore.CoreClient
import com.hiddify.core.api.v2.hcore.StartRequest
import com.hiddify.core.api.v2.hcore.ChangeHiddifySettingsRequest
import com.hiddify.hiddify.utils.GrpcClientProvider

import com.hiddify.core.libbox.CommandServer
import com.hiddify.core.libbox.CommandServerHandler
import com.hiddify.core.libbox.Notification
import com.hiddify.core.libbox.PlatformInterface
import com.hiddify.core.libbox.SystemProxyStatus
import com.app.octovpn.BuildConfig
import com.hiddify.hiddify.MainActivity
import com.hiddify.hiddify.constant.Bugs
import kotlinx.coroutines.DelicateCoroutinesApi
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.GlobalScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.net.HttpURLConnection
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.URL
import java.io.File

class BoxService(
        private val service: Service,
        private val platformInterface: PlatformInterface
)  {

    companion object {
        private const val TAG = "A/BoxService"

        private var initializeOnce = false

        @Volatile
        @JvmStatic
        var isRunning = false
            private set

        @Volatile
        @JvmStatic
        var stopping = false
            internal set

        @Volatile
        @JvmStatic
        var lastStopNote = ""
            internal set

        @Volatile
        @JvmStatic
        var lastStartNote = ""
            internal set
        private lateinit var workingDir: File
        private fun initialize() {
            System.setProperty("GODEBUG", "efence=1,stacktraceback=2");
            System.setProperty("GOGC", "off");
            if (initializeOnce) return
            val baseDir = Application.application.filesDir

            baseDir.mkdirs()
            workingDir = Application.application.getExternalFilesDir(null) ?: return
            workingDir.mkdirs()
            val tempDir = Application.application.cacheDir
            tempDir.mkdirs()
            Log.d(TAG, "base dir: ${baseDir.path}")
            Log.d(TAG, "working dir: ${workingDir.path}")
            Log.d(TAG, "temp dir: ${tempDir.path}")

            Libbox.redirectStderr(File(Settings.workingDir, "stderr.log").path)
            initializeOnce = true
            return
        }

        fun start() {
            val intent = runBlocking {
                withContext(Dispatchers.IO) {
                    Intent(Application.application, Settings.serviceClass())
                }
            }
            ContextCompat.startForegroundService(Application.application, intent)
        }

        fun stop(reason: String = "команда из приложения") {
            OctoEvents.note("VPN: просим остановить — $reason")
            Application.application.sendBroadcast(
                    Intent(Action.SERVICE_CLOSE).setPackage(
                            Application.application.packageName
                    ).putExtra("reason", reason)
            )
        }

    }

    var fileDescriptor: ParcelFileDescriptor? = null

    private val status = MutableLiveData(Status.Stopped)
    private val binder = ServiceBinder(status)
    private val notification = ServiceNotification(status, service)

    private var commandServer: CommandServer? = null
    private var keepAlive: Job? = null
    private var receiverRegistered = false
    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            when (intent.action) {
                Action.SERVICE_CLOSE -> {
                    stopService(intent.getStringExtra("reason") ?: "команда отключить (без причины)")
                }

                PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        serviceUpdateIdleMode()
                    }
                }
            }
        }
    }

    private var activeProfileName = ""
    private suspend fun startService() {
        try {
            status.postValue(Status.Starting)
            Log.d(TAG, "starting service")
            withContext(Dispatchers.Main) {
                notification.show(activeProfileName, R.string.status_starting)
            }

            val selectedConfigPath = Settings.activeConfigPath
            if (selectedConfigPath.isBlank()) {
                stopAndAlert(Alert.EmptyConfiguration)
                return
            }

            activeProfileName = Settings.activeProfileName

            withContext(Dispatchers.Main) {
                notification.show(activeProfileName, R.string.status_starting)
                binder.broadcast {
                    it.onServiceResetLogs(listOf())
                }
            }

            DefaultNetworkMonitor.start()
            Libbox.setMemoryLimit(!Settings.disableMemoryLimit)
            val newService = try {
                Mobile.setup(
                    SetupOptions().also {
                        it.basePath = Settings.baseDir
                        it.workingDir = Settings.workingDir
                        it.tempDir = Settings.tempDir
                        it.fixAndroidStack = com.hiddify.hiddify.bg.Bugs.fixAndroidStack
                        it.mode=4L
                        it.listen= "127.0.0.1:${Settings.grpcServiceModePort}"
                        it.secret=""
                        it.debug = BuildConfig.DEBUG
                    },platformInterface)

            } catch (e: Exception) {
                stopAndAlert(Alert.CreateService, e.message)
                return
            }
            isRunning = true
            status.postValue(Status.Started)

            if (Settings.startCoreAfterStartingService){

                val dbg = StringBuilder()
                try {
                    val core = GrpcClientProvider.grpcClient.create(CoreClient::class)
                    var lastErr: Exception? = null
                    for (i in 0 until 20) {
                        try {
                            val r = core.ChangeHiddifySettings()
                                .execute(ChangeHiddifySettingsRequest(hiddify_settings_json = ""))
                            dbg.appendLine("ChangeHiddifySettings ok after ${i}: $r")
                            lastErr = null
                            break
                        } catch (e: Exception) {
                            lastErr = e
                            delay(250)
                        }
                    }
                    if (lastErr != null) {
                        dbg.appendLine("ChangeHiddifySettings FAILED: $lastErr")
                    } else {
                        val content = File(selectedConfigPath).readText()
                        dbg.appendLine("config bytes=${content.length}, path=$selectedConfigPath")
                        val sr = core.Start().execute(
                            StartRequest(config_content = content, enable_raw_config = true)
                        )
                        dbg.appendLine("Start resp: $sr")
                    }
                } catch (e: Exception) {
                    dbg.appendLine("EXCEPTION: $e")
                } finally {
                    if (BuildConfig.DEBUG) {
                        try { File(Settings.workingDir, "octo-debug.log").writeText(dbg.toString()) } catch (_: Exception) {}
                    }
                }
            }

            withContext(Dispatchers.Main) {
                notification.show(activeProfileName, R.string.status_started)
            }
            notification.start()
            startKeepAlive()
        } catch (e: Exception) {
            stopAndAlert(Alert.StartService, e.message)
            return
        }
    }

    private fun startKeepAlive() {
        keepAlive?.cancel()
        keepAlive = GlobalScope.launch(Dispatchers.IO) {
            while (isActive) {
                delay(15 * 60 * 1000L)
                if (!isActive) break
                pokeChannel()
            }
        }
    }

    private fun pokeChannel() {
        try {
            val proxy = Proxy(Proxy.Type.HTTP, InetSocketAddress("127.0.0.1", 2334))
            val conn = URL("http://cp.cloudflare.com/generate_204")
                .openConnection(proxy) as HttpURLConnection
            conn.connectTimeout = 8000
            conn.readTimeout = 8000
            conn.requestMethod = "GET"
            conn.inputStream.use { it.read() }
            conn.disconnect()
        } catch (_: Exception) {
        }
    }

    fun serviceReload() {
        runBlocking {
            serviceReload0()
        }
    }

    suspend fun serviceReload0() {
        notification.close()
        status.postValue(Status.Starting)

        Mobile.stop()

            startService()

    }

    fun getSystemProxyStatus(): SystemProxyStatus {
        val status = SystemProxyStatus()
        if (service is VPNService) {
            status.available = service.systemProxyAvailable
            status.enabled = service.systemProxyEnabled
        }
        return status
    }

    fun setSystemProxyEnabled(isEnabled: Boolean) {
        serviceReload()
    }

    @RequiresApi(Build.VERSION_CODES.M)
    private fun serviceUpdateIdleMode() {
        if (Application.powerManager.isDeviceIdleMode) {

        } else {

            GlobalScope.launch(Dispatchers.IO) {
                val t0 = SystemClock.elapsedRealtime()
                val waking = GlobalScope.launch(Dispatchers.IO) { runCatching { Mobile.wake() } }
                val ok = withTimeoutOrNull(5000) { waking.join() } != null
                val ms = SystemClock.elapsedRealtime() - t0
                if (!ok) OctoEvents.note("ядро: НЕ ответило на пробуждение за 5 с — похоже, зависло")
                else if (ms > 500) OctoEvents.note("ядро: пробуждение заняло $ms мс")
                if (!ok) {
                    waking.join()
                    OctoEvents.note("ядро: ответило на пробуждение через ${SystemClock.elapsedRealtime() - t0} мс")
                }
            }

        }
    }

    private fun stopService(reason: String) {
        OctoEvents.note("VPN: остановка (${status.value}) — $reason")
        if (status.value == Status.Stopped) {
            stopping = false
            return
        }
        stopping = true
        status.value = Status.Stopping
        keepAlive?.cancel()
        keepAlive = null
        GlobalScope.launch(Dispatchers.IO) {
            try {
                runCatching { fileDescriptor?.close() }
                fileDescriptor = null
                runCatching { DefaultNetworkMonitor.stop() }
                Settings.startedByUser = false

                val closing = GlobalScope.launch(Dispatchers.IO) {
                    runCatching { Mobile.close(4L) }
                }
                val t0 = SystemClock.elapsedRealtime()
                val closed = withTimeoutOrNull(5000) { closing.join() } != null
                val ms = SystemClock.elapsedRealtime() - t0
                lastStopNote = if (closed) "ядро закрылось за $ms мс"
                    else "ядро НЕ закрылось за 5 с — туннель снят без него"
                OctoEvents.note("VPN: $lastStopNote")
            } finally {
                withContext(Dispatchers.Main) {
                    if (receiverRegistered) {
                        runCatching { service.unregisterReceiver(receiver) }
                        receiverRegistered = false
                    }
                    notification.close()
                    isRunning = false
                    status.value = Status.Stopped
                    stopping = false
                    service.stopSelf()
                }
            }
        }
    }

    private suspend fun stopAndAlert(type: Alert, message: String? = null) {
        OctoEvents.note("VPN: остановлен с ошибкой ${type.name}${if (message.isNullOrBlank()) "" else " — $message"}")
        Settings.startedByUser = false
        withContext(Dispatchers.Main) {
            if (receiverRegistered) {
                service.unregisterReceiver(receiver)
                receiverRegistered = false
            }
            notification.close()
            binder.broadcast { callback ->
                callback.onServiceAlert(type.ordinal, message)
            }
            isRunning = false
            status.value = Status.Stopped
        }
    }

    @OptIn(DelicateCoroutinesApi::class)
    @Suppress("SameReturnValue")
    internal fun onStartCommand(): Int {
        if (status.value != Status.Stopped) {
            lastStartNote = "старт пропущен: служба в состоянии ${status.value}"
            OctoEvents.note("VPN: $lastStartNote")
            return Service.START_NOT_STICKY
        }
        lastStartNote = "старт принят"
        OctoEvents.note("VPN: старт принят")
        status.value = Status.Starting

        if (!receiverRegistered) {
            ContextCompat.registerReceiver(service, receiver, IntentFilter().apply {
                addAction(Action.SERVICE_CLOSE)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    addAction(PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED)
                }
            }, ContextCompat.RECEIVER_NOT_EXPORTED)
            receiverRegistered = true
        }

        GlobalScope.launch(Dispatchers.IO) {
            Settings.startedByUser = true
            initialize()

            startService()
        }
        return Service.START_NOT_STICKY
    }

    fun onBind(intent: Intent): IBinder {
        return binder
    }

    fun onDestroy() {
        OctoEvents.note("VPN: служба уничтожена (состояние ${status.value})")
        binder.close()
    }

    fun onRevoke() {
        stopService("система отозвала VPN (другой VPN включён или разрешение снято в настройках)")
    }

    internal fun sendNotification(notification: Notification) {
        return
        val builder =
            NotificationCompat.Builder(service, notification.identifier).setShowWhen(false)
                .setContentTitle(notification.title).setContentText(notification.body)
                .setOnlyAlertOnce(true).setSmallIcon(R.drawable.ic_launcher_foreground)
                .setCategory(NotificationCompat.CATEGORY_EVENT)
                .setPriority(NotificationCompat.PRIORITY_HIGH).setAutoCancel(true)
        if (!notification.subtitle.isNullOrBlank()) {
            builder.setContentInfo(notification.subtitle)
        }
        if (!notification.openURL.isNullOrBlank()) {
            builder.setContentIntent(
                PendingIntent.getActivity(
                    service,
                    0,
                    Intent(
                        service,
                        MainActivity::class.java,
                    ).apply {
                        setAction(Action.SERVICE).setData(Uri.parse(notification.openURL))
                        setFlags(Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)
                    },
                    ServiceNotification.flags,
                ),
            )
        }
        GlobalScope.launch(Dispatchers.Main) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Application.notification.createNotificationChannel(
                    NotificationChannel(
                        notification.identifier,
                        notification.typeName,
                        NotificationManager.IMPORTANCE_HIGH,
                    ),
                )
            }
            Application.notification.notify(notification.typeID, builder.build())
        }
    }

     fun writeDebugMessage(message: String?) {
        Log.d("BoxService", message!!)
        binder.broadcast {
            it.onServiceWriteLog(message)
        }
    }

}
