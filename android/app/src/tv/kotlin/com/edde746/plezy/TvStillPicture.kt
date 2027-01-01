package com.edde746.plezy

import android.app.Activity
import android.graphics.Color
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import com.edde746.plezy.tvlauncher.TvLauncher
import kotlin.math.PI
import kotlin.math.sin

/**
 * Custom fork, TV build only: keeps the TV from covering Plezy with its own
 * screen saver, when that is switched on in the settings.
 *
 * The TV does that once the picture has stood still for ten minutes, and then
 * keeps it up whatever is pressed on the remote of the stick. So shortly
 * before, the whole picture grows and darkens a little and goes back, too
 * slowly for the eye to notice. Nothing happens while a video plays.
 */
object TvStillPicture {
  /** From the last key, or from one time to the next. Over before ten minutes are. */
  private const val EVERY_MS = 510_000L
  private const val LASTS_MS = 30_000L

  /** Moves the edges by about 14 pixels of 1920, that is one in a second. */
  private const val GROWS_BY = 0.015f
  private const val DARKENS_BY = 0.10f

  /** Steps of its own: an animation would be skipped where the system has them off. */
  private const val STEP_MS = 40L

  private val main = Handler(Looper.getMainLooper())
  private var waiting: Runnable? = null
  private var moving: Runnable? = null
  private var shade: View? = null
  private var content: View? = null
  private var told = false

  fun onResumed(activity: Activity) {
    told = false
    await(activity)
  }

  fun onPaused() {
    waiting?.let { main.removeCallbacks(it) }
    waiting = null
    stop()
  }

  /** A key arrived. */
  fun onUserInteraction(activity: Activity) {
    told = false
    stop()
    // Not while leaving the app, see [onPaused].
    if (waiting != null) await(activity)
  }

  private fun await(activity: Activity) {
    waiting?.let { main.removeCallbacks(it) }
    waiting = Runnable {
      if (TvLauncher.isEnabled(activity, TvLauncher.KEY_KEEP_PICTURE) && !isPlaying(activity)) move(activity)
      await(activity)
    }.also { main.postDelayed(it, EVERY_MS) }
  }

  /** The player keeps the screen on, and only while it plays. */
  private fun isPlaying(activity: Activity): Boolean =
    (activity.window?.attributes?.flags ?: 0) and WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON != 0

  private fun move(activity: Activity) {
    stop()
    val window = activity.window?.decorView as? ViewGroup ?: return
    val picture = window.findViewById<View>(android.R.id.content) ?: return
    val dark = View(activity).apply {
      setBackgroundColor(Color.BLACK)
      alpha = 0f
      isFocusable = false
      importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
    }
    window.addView(dark, ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
    shade = dark
    content = picture
    val start = SystemClock.elapsedRealtime()
    moving = object : Runnable {
      override fun run() {
        val done = (SystemClock.elapsedRealtime() - start).toFloat() / LASTS_MS
        // A video that started by itself wants its picture as it is.
        if (done >= 1f || isPlaying(activity)) return stop()
        val wave = sin(done * PI).toFloat()
        val amount = wave * wave
        picture.scaleX = 1f + GROWS_BY * amount
        picture.scaleY = 1f + GROWS_BY * amount
        dark.alpha = DARKENS_BY * amount
        main.postDelayed(this, STEP_MS)
      }
    }.also { main.post(it) }
    if (!told) TvScreenWatch.note("pictureMoved")
    told = true
  }

  private fun stop() {
    moving?.let { main.removeCallbacks(it) }
    moving = null
    content?.run {
      scaleX = 1f
      scaleY = 1f
    }
    content = null
    shade?.let { (it.parent as? ViewGroup)?.removeView(it) }
    shade = null
  }
}
