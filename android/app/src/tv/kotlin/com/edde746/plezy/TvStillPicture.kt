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
  /** How long the picture stands still at most. Over before ten minutes are. */
  private const val EVERY_MS = 510_000L
  private const val CHECK_MS = 5_000L
  private const val LASTS_MS = 30_000L

  /** Moves the edges by about 14 pixels of 1920, that is one in a second. */
  private const val GROWS_BY = 0.015f
  private const val DARKENS_BY = 0.10f

  /** Steps of its own: an animation would be skipped where the system has them off. */
  private const val STEP_MS = 40L

  private val main = Handler(Looper.getMainLooper())
  private var check: Runnable? = null
  private var stillSince = 0L
  private var moving: Runnable? = null
  private var shade: View? = null
  private var content: View? = null
  private var told = false

  fun onResumed(activity: Activity) {
    onPaused()
    told = false
    stillSince = SystemClock.elapsedRealtime()
    check = object : Runnable {
      override fun run() {
        look(activity)
        main.postDelayed(this, CHECK_MS)
      }
    }.also { main.postDelayed(it, CHECK_MS) }
  }

  fun onPaused() {
    check?.let { main.removeCallbacks(it) }
    check = null
    stop()
  }

  /** A key arrived. */
  fun onUserInteraction() {
    told = false
    stillSince = SystemClock.elapsedRealtime()
    stop()
  }

  /**
   * Looks at the player itself, as not every pause comes with a key: play/pause
   * on the remote and Alexa go past the window.
   */
  private fun look(activity: Activity) {
    val now = SystemClock.elapsedRealtime()
    if (isPlaying(activity)) {
      stillSince = now
      told = false
    } else if (now - stillSince >= EVERY_MS) {
      stillSince = now
      if (TvLauncher.isEnabled(activity, TvLauncher.KEY_KEEP_PICTURE)) move(activity)
    }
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
