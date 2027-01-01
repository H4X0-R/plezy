package com.edde746.plezy.tvlauncher

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.os.SystemClock
import android.provider.Settings
import android.util.Log

/**
 * Custom fork, TV build only: Fire TV autostart, wake-up and Home-key
 * redirect for Plezy. Shared state and actions used by [TvLauncherService],
 * [TvBootReceiver] and the settings channel.
 */
object TvLauncher {
  private const val TAG = "PlezyTvLauncher"
  private const val PREFS = "plezy_tv_launcher"

  const val KEY_BOOT_START = "bootStart"
  const val KEY_AFTER_STANDBY = "afterStandby"
  const val KEY_HOME_REDIRECT = "homeRedirect"

  /** See TvStillPicture; the only one that is off unless switched on. */
  const val KEY_KEEP_PICTURE = "keepPicture"
  private const val KEY_PAUSED_UNTIL = "homeRedirectPausedUntil"
  private const val KEY_LAST_BOOT_LAUNCH = "lastBootLaunchBootTime"

  /** Amazon's Fire TV launcher and the one activity we react to. */
  const val AMAZON_LAUNCHER_PACKAGE = "com.amazon.tv.launcher"
  const val AMAZON_HOME_ACTIVITY = "com.amazon.tv.launcher.ui.HomeActivity_vNext"
  private const val AMAZON_SETTINGS_ACTIVITY = "com.amazon.tv.launcher.ui.MainSettingsActivity"

  /** Minimum time between two automatic launches (debounce / loop guard). */
  private const val DEBOUNCE_MS = 2_000L

  /** "Amazon-Startseite öffnen" pauses the redirect at most this long. */
  private const val MAX_PAUSE_MS = 30 * 60_000L

  /** Only the first service connect / boot broadcast this soon after boot counts as "boot". */
  private const val BOOT_WINDOW_MS = 10 * 60_000L

  @Volatile private var lastLaunchAt = 0L

  fun prefs(context: Context): SharedPreferences =
    context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

  fun isEnabled(context: Context, key: String): Boolean = prefs(context).getBoolean(key, key != KEY_KEEP_PICTURE)

  fun setEnabled(context: Context, key: String, value: Boolean) {
    require(key in setOf(KEY_BOOT_START, KEY_AFTER_STANDBY, KEY_HOME_REDIRECT, KEY_KEEP_PICTURE)) { "Unknown key $key" }
    prefs(context).edit().putBoolean(key, value).apply()
  }

  // ---- Home redirect pause ("Amazon-Startseite öffnen") ----

  fun isRedirectPaused(context: Context): Boolean =
    prefs(context).getLong(KEY_PAUSED_UNTIL, 0L) > System.currentTimeMillis()

  fun pauseRedirect(context: Context) {
    prefs(context).edit().putLong(KEY_PAUSED_UNTIL, System.currentTimeMillis() + MAX_PAUSE_MS).apply()
  }

  fun resumeRedirect(context: Context) {
    if (prefs(context).contains(KEY_PAUSED_UNTIL)) prefs(context).edit().remove(KEY_PAUSED_UNTIL).apply()
  }

  // ---- Accessibility service state ----

  fun serviceComponent(context: Context) = ComponentName(context.packageName, TvLauncherService::class.java.name)

  fun isServiceEnabled(context: Context): Boolean {
    val enabled = Settings.Secure.getString(
      context.contentResolver,
      Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES
    ) ?: return false
    val ours = serviceComponent(context)
    return enabled.split(':').any { ComponentName.unflattenFromString(it.trim()) == ours }
  }

  // ---- Launching ----

  /**
   * Brings Plezy to the front like the launcher would: the existing task (and
   * any running playback) comes forward, nothing is restarted or duplicated.
   * Debounced so repeated triggers cannot loop.
   */
  fun bringToFront(context: Context, reason: String): Boolean {
    val now = SystemClock.elapsedRealtime()
    if (now - lastLaunchAt < DEBOUNCE_MS) {
      Log.d(TAG, "skip ($reason): debounced")
      return false
    }
    val pm = context.packageManager
    val intent = pm.getLeanbackLaunchIntentForPackage(context.packageName)
      ?: pm.getLaunchIntentForPackage(context.packageName)
      ?: return false
    intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED)
    return try {
      lastLaunchAt = now
      context.startActivity(intent)
      Log.i(TAG, "brought Plezy to front ($reason)")
      true
    } catch (e: Exception) {
      Log.w(TAG, "could not start Plezy ($reason)", e)
      false
    }
  }

  /**
   * Autostart after boot, at most once per boot. Called from the boot
   * receiver and when the accessibility service connects (whichever is first).
   */
  fun maybeLaunchAfterBoot(context: Context, reason: String): Boolean {
    if (!isEnabled(context, KEY_BOOT_START)) return false
    val sinceBoot = SystemClock.elapsedRealtime()
    if (sinceBoot > BOOT_WINDOW_MS) return false
    // Boot time rounded to 10 s identifies this boot.
    val bootTime = (System.currentTimeMillis() - sinceBoot) / 10_000L
    val prefs = prefs(context)
    if (prefs.getLong(KEY_LAST_BOOT_LAUNCH, -1L) == bootTime) return false
    prefs.edit().putLong(KEY_LAST_BOOT_LAUNCH, bootTime).apply()
    return bringToFront(context, reason)
  }

  // ---- System screens ----

  /** Fire TV settings; falls back to the generic Android settings. */
  fun openFireTvSettings(context: Context): Boolean {
    val candidates = listOf(
      Intent().setComponent(ComponentName(AMAZON_LAUNCHER_PACKAGE, AMAZON_SETTINGS_ACTIVITY)),
      Intent(Settings.ACTION_SETTINGS),
    )
    return startFirst(context, candidates)
  }

  /** Accessibility settings, if the device offers them. */
  fun openAccessibilitySettings(context: Context): Boolean =
    startFirst(context, listOf(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS), Intent(Settings.ACTION_SETTINGS)))

  /** Amazon's home screen, with the Home redirect paused until Plezy is back. */
  fun openAmazonHome(context: Context): Boolean {
    pauseRedirect(context)
    val candidates = listOf(
      Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME).setPackage(AMAZON_LAUNCHER_PACKAGE),
      Intent().setComponent(ComponentName(AMAZON_LAUNCHER_PACKAGE, AMAZON_HOME_ACTIVITY)),
    )
    val ok = startFirst(context, candidates)
    if (!ok) resumeRedirect(context)
    return ok
  }

  private fun startFirst(context: Context, intents: List<Intent>): Boolean {
    for (intent in intents) {
      try {
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
        return true
      } catch (e: Exception) {
        Log.d(TAG, "cannot open ${intent.component ?: intent.action}", e)
      }
    }
    return false
  }
}
