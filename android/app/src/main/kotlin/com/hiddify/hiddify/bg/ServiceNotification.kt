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
import android.os.Build
import android.util.Log
import androidx.annotation.StringRes
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.lifecycle.MutableLiveData
import com.hiddify.core.api.v2.config.Protocol
import com.hiddify.core.api.v2.hcommon.Empty
import com.hiddify.core.api.v2.hcore.CoreClient
import com.hiddify.core.api.v2.hcore.SelectOutboundRequest
import com.hiddify.core.api.v2.hcore.SystemInfo
import com.hiddify.core.api.v2.hello.HelloClient
import com.hiddify.core.api.v2.hello.HelloRequest
import com.hiddify.hiddify.Application
import com.hiddify.hiddify.MainActivity
import com.hiddify.hiddify.Settings
import com.hiddify.hiddify.constant.Action
import com.hiddify.hiddify.constant.Status

import com.hiddify.core.libbox.Libbox
import com.hiddify.hiddify.Application.Companion.notification
import com.hiddify.hiddify.utils.GrpcClientProvider
import com.squareup.wire.GrpcClient
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.GlobalScope
import kotlinx.coroutines.isActive

import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.coroutines.channels.SendChannel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import java.io.IOException
import kotlinx.coroutines.delay
import kotlinx.coroutines.CancellationException
class ServiceNotification(private val status: MutableLiveData<Status>, private val service: Service) : BroadcastReceiver(){
    companion object {
        private const val notificationId = 1
        private const val notificationChannel = "service"
        var coreClient: CoreClient?=null

        var onStats: ((up: Long, down: Long, currentOutbound: String) -> Unit)? = null

        @Volatile
        var activeInstance: ServiceNotification? = null

        @Volatile
        var lastSelectedOutbound: String = ""

        @Volatile
        var lastDelays: Map<String, Int> = emptyMap()

        const val BRAND = "OCTO Connect"

        fun octoStopLabel(): String = try {
            Application.application.applicationContext
                .getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
                .getString("flutter.octo_notif_stop", "") ?: ""
        } catch (e: Exception) {
            ""
        }

        fun octoLine(): String = try {
            Application.application.applicationContext
                .getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
                .getString("flutter.octo_notif_line", "") ?: ""
        } catch (e: Exception) {
            ""
        }
        val flags =
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0

        fun checkPermission(): Boolean {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
                return true
            }
            return Application.notification.areNotificationsEnabled()
        }
    }
    val streamingCoroutineScope = CoroutineScope(Dispatchers.IO + SupervisorJob())

    private var receiverRegistered = false

    private val notificationBuilder by lazy {
        NotificationCompat.Builder(service, notificationChannel)
                .setShowWhen(false)
                .setOngoing(true)
                .setContentTitle(BRAND)
                .setOnlyAlertOnce(true)
                .setSmallIcon(R.drawable.ic_stat_logo)
                .setCategory(NotificationCompat.CATEGORY_SERVICE)
                .setContentIntent(
                        PendingIntent.getActivity(
                                service,
                                0,
                                Intent(
                                        service,
                                        MainActivity::class.java
                                ).setFlags(Intent.FLAG_ACTIVITY_REORDER_TO_FRONT),
                                flags
                        )
                )
                .setPriority(NotificationCompat.PRIORITY_LOW)
    }

    private fun applyStopAction() {
        val label = octoStopLabel().ifBlank { service.getString(R.string.stop) }
        notificationBuilder.clearActions()
        notificationBuilder.addAction(
            NotificationCompat.Action.Builder(
                0, label, PendingIntent.getBroadcast(
                    service, 0,
                    Intent(Action.SERVICE_CLOSE).setPackage(
                        Application.application.packageName
                    ).putExtra("reason", "кнопка в уведомлении"),
                    flags
                )
            ).build()
        )
    }

    fun show(profileName: String, @StringRes contentTextId: Int) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Application.notification.createNotificationChannel(
                NotificationChannel(
                    notificationChannel, "hiddify service", NotificationManager.IMPORTANCE_LOW
                )
            )
        }
        applyStopAction()
        service.startForeground(
            notificationId, notificationBuilder
                .setContentTitle(BRAND)
                .setContentText(octoLine().ifBlank { service.getString(contentTextId) }).build()
        )
    }

    suspend fun start() {
        if (Settings.dynamicNotification && checkPermission()) {

            startListenSystemInfo()
            activeInstance = this
            withContext(Dispatchers.Main) {
                registerReceiver()
            }
        }
    }

    fun resumeListening() {
        startListenSystemInfo()
    }

    private fun registerReceiver() {
        service.registerReceiver(this, IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_SCREEN_OFF)
        })
        receiverRegistered = true
    }

    fun updateStatus(previous:SystemInfo,status: SystemInfo) {
        val uplink=status.uplink_total - previous.uplink_total
        val downlink=status.downlink_total - previous.downlink_total
        val outbound = status.current_outbound.ifBlank { lastSelectedOutbound }
        onStats?.invoke(uplink, downlink, outbound)

        if (graceTicks > 0) {

            graceTicks--
            stallTicks = 0
        } else if (status.connections_out > 0 && uplink > 0 && downlink == 0L) {
            stallTicks++
            if (stallTicks >= stallLimitSeconds) onDataPlaneStall()
        } else {

            stallTicks = 0
        }

        val speeds = "↓ ${Libbox.formatBytes(downlink)}/s   ↑ ${Libbox.formatBytes(uplink)}/s"
        val line = octoLine()
        val content = if (line.isBlank()) speeds else "$line\n$speeds"
        applyStopAction()
        Application.notificationManager.notify(
                notificationId,
                notificationBuilder
                        .setContentTitle(BRAND)
                        .setContentText(content)
                        .setStyle(NotificationCompat.BigTextStyle().bigText(content))
                        .build()
        )
    }

    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_SCREEN_ON -> {
                startListenSystemInfo()
            }

            Intent.ACTION_SCREEN_OFF -> {
                stopListenSystemInfo()
            }
        }
    }

    fun close() {
        if (activeInstance === this) activeInstance = null
        stopListenSystemInfo()
        ServiceCompat.stopForeground(service, ServiceCompat.STOP_FOREGROUND_REMOVE)
        if (receiverRegistered) {
            service.unregisterReceiver(this)
            receiverRegistered = false
        }
    }

    private var streamingJob: Job? = null
    private var outboundsJob: Job? = null

    private val stallLimitSeconds = 20
    private val switchGraceSeconds = 25
    private var stallTicks = 0
    private var graceTicks = 0

    private val deadOutbounds = mutableSetOf<String>()

    @Volatile private var selectorTag: String = ""
    @Volatile private var selectorSelected: String = ""
    @Volatile private var selectorItems: List<String> = emptyList()

    private fun onDataPlaneStall() {
        val group = selectorTag
        if (group.isEmpty() || selectorItems.isEmpty()) {
            Log.w("notification", "stall detected but no selector group known — cannot switch")
            return
        }

        if (selectorSelected.isNotEmpty()) deadOutbounds.add(selectorSelected)
        if (lastSelectedOutbound.isNotEmpty()) deadOutbounds.add(lastSelectedOutbound)

        var candidates = selectorItems.filter { it !in deadOutbounds }
        if (candidates.isEmpty()) {

            Log.w("notification", "watchdog: all outbounds blacklisted — clearing and retrying")
            deadOutbounds.clear()
            candidates = selectorItems.filter { it != selectorSelected }
            if (candidates.isEmpty()) return
        }

        val delays = lastDelays
        val next = candidates.minByOrNull {
            val d = delays[it] ?: 0
            if (d > 0) d else Int.MAX_VALUE - 1
        } ?: return

        Log.w("notification", "watchdog: data-plane stalled on '$selectorSelected' (leaf '$lastSelectedOutbound') → switching to '$next'")
        stallTicks = 0
        graceTicks = switchGraceSeconds
        streamingCoroutineScope.launch(Dispatchers.IO) {
            try {
                (coreClient ?: GrpcClientProvider.grpcClient.create(CoreClient::class))
                    .SelectOutbound()
                    .execute(SelectOutboundRequest(group_tag = group, outbound_tag = next))
            } catch (e: Exception) {
                Log.e("notification", "watchdog: SelectOutbound failed", e)
            }
        }
    }

    private fun startListenOutbounds(coreClient: CoreClient) {
        outboundsJob?.cancel()
        outboundsJob = streamingCoroutineScope.launch(Dispatchers.IO) {
            try {
                val (send, recv) = coreClient.OutboundsInfo().executeIn(this)
                send.send(Empty())
                send.close()
                for (list in recv) {
                    val groups = list.items

                    groups.firstOrNull { it.type == "selector" }?.let { sel ->
                        selectorTag = sel.tag
                        selectorSelected = sel.selected
                        selectorItems = sel.items.map { it.tag }.filter { it.isNotEmpty() }
                    }
                    var current = groups.firstOrNull { it.type == "selector" }?.selected ?: ""

                    var guard = 0
                    while (guard++ < 5) {
                        val g = groups.firstOrNull { it.tag == current } ?: break
                        if (g.type != "selector" && g.type != "urltest") break
                        if (g.selected.isEmpty()) break
                        current = g.selected
                    }
                    if (current.isNotEmpty()) lastSelectedOutbound = current

                    val delays = HashMap<String, Int>()
                    for (g in groups) {
                        for (it in g.items) {
                            if (it.tag.isNotEmpty()) delays[it.tag] = it.url_test_delay
                        }
                    }
                    if (delays.isNotEmpty()) lastDelays = delays
                }
            } catch (e: CancellationException) {

            } catch (e: Exception) {
                Log.e("notification", "OutboundsInfo stream failed", e)
            }
        }
    }

    fun startListenSystemInfo() {

        Log.d("notification","startListenSystemInfo")
        streamingJob?.cancel()

        streamingJob = streamingCoroutineScope.launch(Dispatchers.IO) {
            Log.d("notification", "startListenSystemInfo-launch")

            val coreClient = GrpcClientProvider.grpcClient.create(CoreClient::class)
            Companion.coreClient = coreClient
            startListenOutbounds(coreClient)

            try {
                var previous = coreClient.GetSystemInfo().executeBlocking(Empty())

                while (isActive) {
                    delay(1_000)
                    val current = coreClient.GetSystemInfo().executeBlocking(Empty())
                    updateStatus(previous,current)
                    previous = current
                }
            } catch (e: CancellationException) {

                Log.d("notification", "SystemInfo polling cancelled")
                notification.cancel(notificationId)
            } catch (e: Exception) {
                Log.e("notification", "SystemInfo polling failed", e)
                notification.cancel(notificationId)
            }
        }
    }
    fun stopListenSystemInfo(){
        try {
            streamingJob?.cancel()
            outboundsJob?.cancel()
            lastSelectedOutbound = ""
            lastDelays = emptyMap()
        }catch (e: Exception){
            Log.d("notification", "Exception ${e}")
        }
    }
}
