package com.edde746.plezy

import android.app.Activity
import android.graphics.Color
import android.os.Handler
import android.os.Looper
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager

/**
 * Custom fork, TV build only: keeps the TV from covering Plezy with its own
 * screen saver.
 *
 * The TV does that once the picture has stood still for ten minutes, and then
 * keeps it up whatever is pressed on the remote of the stick. So whenever
 * nothing was pressed for a while, the whole picture fades to grey and back.
 * Grey, because that is a change for dark and bright pages alike. Nothing
 * happens while a video plays.
 */
object TvStillPicture {
  /** Twice before the TV has had enough. */
  private const val EVERY_MS = 4 * 60_000L
  private const val FADE_MS = 600L
  private const val HOLD_MS = 500L
  private val GREY = Color.rgb(0x60, 0x60, 0x60)

  private val main = Handler(Looper.getMainLooper())
  private var waiting: Runnable? = null
  private var cover: View? = null
  private var told = false

  fun onResumed(activity: Activity) {
    told = false
    await(activity)
  }

  fun onPaused() {
    waiting?.let { main.removeCallbacks(it) }
    waiting = null
    uncover()
  }

  /** A key arrived: what is shown is wanted at once. */
  fun onUserInteraction(activity: Activity) {
    told = false
    uncover()
    // Not while leaving the app, see [onPaused].
    if (waiting != null) await(activity)
  }

  private fun await(activity: Activity) {
    waiting?.let { main.removeCallbacks(it) }
    waiting = Runnable {
      if (!isPlaying(activity)) move(activity)
      await(activity)
    }.also { main.postDelayed(it, EVERY_MS) }
  }

  /** The player keeps the screen on, and only while it plays. */
  private fun isPlaying(activity: Activity): Boolean =
    (activity.window?.attributes?.flags ?: 0) and WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON != 0

  private fun move(activity: Activity) {
    val window = activity.window?.decorView as? ViewGroup ?: return
    uncover()
    val view = View(activity).apply {
      setBackgroundColor(GREY)
      alpha = 0f
      isFocusable = false
      importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
    }
    cover = view
    window.addView(view, ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
    view.animate().alpha(1f).setDuration(FADE_MS).withEndAction {
      view.animate().alpha(0f).setStartDelay(HOLD_MS).setDuration(FADE_MS).withEndAction {
        if (cover === view) uncover()
      }
    }
    if (!told) TvScreenWatch.note("pictureMoved")
    told = true
  }

  private fun uncover() {
    val view = cover ?: return
    cover = null
    view.animate().cancel()
    (view.parent as? ViewGroup)?.removeView(view)
  }
}
