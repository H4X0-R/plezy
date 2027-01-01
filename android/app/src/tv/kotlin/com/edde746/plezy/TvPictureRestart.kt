package com.edde746.plezy

import android.app.Activity
import android.content.Context
import android.hardware.display.DisplayManager
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.view.Display
import android.view.WindowManager
import kotlin.math.abs

/**
 * Custom fork, TV build only: brings the picture back after the TV has covered
 * it with its own screen saver.
 *
 * The TV does that once the picture has stood still for ten minutes, and keeps
 * it up whatever is pressed on the remote of the stick. So the first key after
 * that long starts the HDMI signal anew: another refresh rate for a moment,
 * then the one before. Nothing happens while a video plays.
 */
object TvPictureRestart {
  private const val TAG = "TvPictureRestart"

  /** The TV counts from the last change of the picture, never from earlier. */
  private const val STANDS_STILL_MS = 10 * 60_000L
  private const val CHECK_MS = 20_000L

  /** How long the other refresh rate stays; the TV needs about a second to take it. */
  private const val OTHER_RATE_MS = 2_000L

  private val main = Handler(Looper.getMainLooper())
  private var stillSince = SystemClock.elapsedRealtime()
  private var check: Runnable? = null
  private var restarting = false

  /** Plezy is in front (again): what was shown before was another picture. */
  fun onResumed(activity: Activity) {
    stillSince = SystemClock.elapsedRealtime()
    onPaused()
    check = object : Runnable {
      override fun run() {
        if (isPlaying(activity)) stillSince = SystemClock.elapsedRealtime()
        main.postDelayed(this, CHECK_MS)
      }
    }.also { main.postDelayed(it, CHECK_MS) }
  }

  fun onPaused() {
    check?.let { main.removeCallbacks(it) }
    check = null
  }

  /** A key arrived. */
  fun onUserInteraction(activity: Activity) {
    val now = SystemClock.elapsedRealtime()
    val stoodStill = now - stillSince >= STANDS_STILL_MS
    stillSince = now
    if (!stoodStill || restarting || isPlaying(activity)) return
    try {
      restart(activity)
    } catch (e: RuntimeException) {
      Log.w(TAG, "picture not restarted", e)
    }
  }

  /** The player keeps the screen on, and only while it plays. */
  private fun isPlaying(activity: Activity): Boolean =
    (activity.window?.attributes?.flags ?: 0) and WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON != 0

  private fun restart(activity: Activity) {
    val display = (activity.getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager)
      ?.getDisplay(Display.DEFAULT_DISPLAY) ?: return
    val current = display.mode
    // Same size, so that nothing is laid out again. 59.94 and 60 Hz are one and
    // the same to many TVs, 50 Hz is known to all of them here.
    val other = display.supportedModes
      .filter { it.physicalWidth == current.physicalWidth && it.physicalHeight == current.physicalHeight }
      .filter { abs(it.refreshRate - current.refreshRate) > 1f }
      .minByOrNull { abs(it.refreshRate - 50f) }
    if (other == null) {
      TvScreenWatch.note("pictureKept")
      return
    }
    val before = activity.window.attributes.preferredDisplayModeId
    Log.i(TAG, "restart: ${current.refreshRate} -> ${other.refreshRate} Hz and back")
    restarting = true
    prefer(activity, other.modeId)
    main.postDelayed({
      restarting = false
      TvScreenWatch.note(if (display.mode.modeId == other.modeId) "pictureRestarted" else "pictureKept")
      // A video that started meanwhile has asked for a rate of its own.
      if (activity.window?.attributes?.preferredDisplayModeId == other.modeId) prefer(activity, before)
    }, OTHER_RATE_MS)
  }

  private fun prefer(activity: Activity, modeId: Int) {
    val window = activity.window ?: return
    val attributes = window.attributes
    attributes.preferredDisplayModeId = modeId
    window.attributes = attributes
  }
}
