package com.edde746.plezy.tvlauncher

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper

/**
 * Custom fork, TV build only: starts Plezy after boot ("Beim Einschalten
 * starten"). Android 11 allows the background start because Plezy's
 * accessibility service is bound; without it the start is simply refused.
 * [TvLauncher.maybeLaunchAfterBoot] makes sure this and the service's own
 * check start Plezy at most once per boot.
 */
class TvBootReceiver : BroadcastReceiver() {
  override fun onReceive(context: Context, intent: Intent) {
    if (intent.action != Intent.ACTION_BOOT_COMPLETED) return
    if (!TvLauncher.isEnabled(context, TvLauncher.KEY_BOOT_START)) return
    val pending = goAsync()
    val appContext = context.applicationContext
    Handler(Looper.getMainLooper()).postDelayed({
      try {
        TvLauncher.maybeLaunchAfterBoot(appContext, "boot_completed")
      } finally {
        pending.finish()
      }
    }, 2_500L)
  }
}
