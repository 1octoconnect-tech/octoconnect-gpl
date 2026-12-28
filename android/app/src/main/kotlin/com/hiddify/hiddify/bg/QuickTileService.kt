package com.hiddify.hiddify.bg

import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import androidx.annotation.RequiresApi
import com.hiddify.hiddify.Settings

@RequiresApi(Build.VERSION_CODES.N)
class QuickTileService : TileService() {

    override fun onStartListening() {
        super.onStartListening()
        sync()
    }

    override fun onClick() {
        super.onClick()
        if (BoxService.isRunning) {
            BoxService.stop("быстрая плитка")
        } else {

            if (Settings.activeConfigPath.isBlank()) {
                openApp()
                return
            }
            Settings.startedByUser = true
            BoxService.start()
        }

        qsTile?.apply {
            state = Tile.STATE_UNAVAILABLE
            updateTile()
        }
    }

    private fun openApp() {
        val intent = packageManager.getLaunchIntentForPackage(packageName) ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startActivityAndCollapse(
                android.app.PendingIntent.getActivity(
                    this,
                    0,
                    intent,
                    android.app.PendingIntent.FLAG_IMMUTABLE
                )
            )
        } else {
            @Suppress("DEPRECATION")
            startActivityAndCollapse(intent)
        }
    }

    private fun sync() {
        val tile = qsTile ?: return
        tile.state = if (BoxService.isRunning) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE

        tile.label = ServiceNotification.BRAND
        tile.updateTile()
    }
}
