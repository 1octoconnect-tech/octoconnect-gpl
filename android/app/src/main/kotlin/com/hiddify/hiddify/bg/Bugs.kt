package com.hiddify.hiddify.bg

import com.app.octovpn.BuildConfig

import android.os.Build

object Bugs {

    val fixAndroidStack =
        BuildConfig.DEBUG ||
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.N &&
                Build.VERSION.SDK_INT <= Build.VERSION_CODES.N_MR1 ||
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.P
}
