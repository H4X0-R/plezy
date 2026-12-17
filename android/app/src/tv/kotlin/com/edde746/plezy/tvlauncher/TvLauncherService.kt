package com.edde746.plezy.tvlauncher

import android.accessibilityservice.AccessibilityService
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Handler
import android.os.Looper
import android.view.accessibility.AccessibilityEvent
import androidx.core.content.ContextCompat

/**
 * Custom fork, TV build only.
 *
 * Accessibility service that keeps Plezy in front on Fire TV:
 * - Home key: when Amazon's home screen (HomeActivity_vNext, and only that
 *   activity) comes to the front, Plezy is brought back.
 * - Wake-up: SCREEN_ON (runtime-registered, it cannot be declared in the
 *   manifest) brings Plezy to the front.
 * - Boot: first connect after boot starts Plezy once.
 *
 * Its configuration (res/xml/tv_launcher_accessibility.xml) only subscribes
 * to window-state changes of com.amazon.tv.launcher, does not filter keys and
 * cannot read window content. An enabled accessibility service is also what
 * lets Android 11 start Plezy from the background.
 */
class TvLauncherService : AccessibilityService() {
  private val handler = Handler(Looper.getMainLooper())
  private var screenReceiver: BroadcastReceiver? = null

  override fun onServiceConnected() {
    super.onServiceConnected()
    val receiver = object : BroadcastReceiver() {
      override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
          Intent.ACTION_SCREEN_ON -> {
            if (TvLauncher.isEnabled(context, TvLauncher.KEY_AFTER_STANDBY)) {
              handler.postDelayed({ TvLauncher.bringToFront(this@TvLauncherService, "screen_on") }, WAKE_DELAY_MS)
            }
          }
          // A pause from "Amazon-Startseite öffnen" ends with standby.
          Intent.ACTION_SCREEN_OFF -> TvLauncher.resumeRedirect(context)
        }
      }
    }
    val filter = IntentFilter().apply {
      addAction(Intent.ACTION_SCREEN_ON)
      addAction(Intent.ACTION_SCREEN_OFF)
    }
    ContextCompat.registerReceiver(this, receiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED)
    screenReceiver = receiver

    handler.postDelayed({ TvLauncher.maybeLaunchAfterBoot(this, "service_connected") }, BOOT_DELAY_MS)
  }

  override fun onAccessibilityEvent(event: AccessibilityEvent?) {
    if (event == null || event.eventType != AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) return
    if (event.packageName?.toString() != TvLauncher.AMAZON_LAUNCHER_PACKAGE) return
    // Only the home screen. MainSettingsActivity and everything else in the
    // same package must stay reachable.
    if (event.className?.toString() != TvLauncher.AMAZON_HOME_ACTIVITY) return
    if (!TvLauncher.isEnabled(this, TvLauncher.KEY_HOME_REDIRECT)) return
    if (TvLauncher.isRedirectPaused(this)) return
    TvLauncher.bringToFront(this, "home")
  }

  override fun onInterrupt() = Unit

  override fun onDestroy() {
    handler.removeCallbacksAndMessages(null)
    screenReceiver?.let { runCatching { unregisterReceiver(it) } }
    screenReceiver = null
    super.onDestroy()
  }

  private companion object {
    /** Fire TV shows its own screen right after waking; come in after it. */
    const val WAKE_DELAY_MS = 800L

    /** Let the Fire TV launcher finish its boot animation first. */
    const val BOOT_DELAY_MS = 2_500L
  }
}
