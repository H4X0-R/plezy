package com.edde746.plezy

import android.app.Activity
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.view.WindowManager
import com.edde746.plezy.tvlauncher.TvLauncher
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import kotlin.concurrent.thread

/**
 * Custom fork, TV build only: ends the TV's own screen saver over Plezy as soon
 * as it comes, when that is switched on in the settings.
 *
 * The TV shows it once the picture has stood still for ten minutes, and then
 * keeps it up whatever is pressed on the remote of the stick. Being told to
 * switch on ends it, but nothing sent over the network starts the ten minutes
 * again, neither that nor a key like volume. So it is told right when the saver
 * is due. An app may not say so over HDMI, so the home server has Home Assistant
 * say it. Nothing happens while a video plays or the TV is off.
 */
object TvAwake {
  private const val TAG = "TvAwake"
  private const val ADDRESS = "http://10.1.1.3:8098/fernseher"
  private const val TIMEOUT_MS = 5_000

  /** The saver comes after this long, and again this long after it was ended. */
  private const val SAVER_MS = 600_000L

  /** Around then the TV is told with every check, as the moment is not exact. */
  private const val BEFORE_MS = 5_000L
  private const val AFTER_MS = 45_000L

  /** In between, should it come at another time. */
  private const val OTHERWISE_MS = 60_000L
  private const val CHECK_MS = 5_000L
  private const val TRIES = 3
  private const val AGAIN_MS = 20_000L

  private val main = Handler(Looper.getMainLooper())
  private var check: Runnable? = null
  private var retry: Runnable? = null
  private var stillSince = 0L
  private var lastWake = 0L
  private var told: String? = null

  fun onResumed(activity: Activity) {
    onPaused()
    onUserInteraction()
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
    dropRetry()
  }

  /** A key arrived. */
  fun onUserInteraction() {
    told = null
    stillSince = SystemClock.elapsedRealtime()
    dropRetry()
  }

  /**
   * Looks at the player itself, as not every pause comes with a key: play/pause
   * on the remote and Alexa go past the window.
   */
  private fun look(activity: Activity) {
    val now = SystemClock.elapsedRealtime()
    if (isPlaying(activity)) {
      onUserInteraction()
      return
    }
    val still = now - stillSince
    if (still < SAVER_MS - BEFORE_MS) return
    val sinceDue = (still + BEFORE_MS) % SAVER_MS
    val isDue = sinceDue < BEFORE_MS + AFTER_MS
    if (!isDue && now - lastWake < OTHERWISE_MS) return
    lastWake = now
    dropRetry()
    // While it is due, the next check is the next try.
    if (TvLauncher.isEnabled(activity, TvLauncher.KEY_KEEP_PICTURE)) wake(if (isDue) 1 else TRIES)
  }

  /** The player keeps the screen on, and only while it plays. */
  private fun isPlaying(activity: Activity): Boolean =
    (activity.window?.attributes?.flags ?: 0) and WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON != 0

  private fun wake(tries: Int) {
    // It would switch the TV on.
    if (TvScreenWatch.isTvGone) return
    thread(name = TAG) {
      val reached = send()
      main.post {
        // Meanwhile Plezy was left.
        if (check == null) return@post
        if (reached) {
          tell("tvKeptAwake")
        } else if (tries > 1) {
          retry = Runnable { wake(tries - 1) }.also { main.postDelayed(it, AGAIN_MS) }
        } else {
          tell("tvNotReached")
        }
      }
    }
  }

  private fun send(): Boolean {
    var connection: HttpURLConnection? = null
    return try {
      connection = (URL(ADDRESS).openConnection() as HttpURLConnection).apply {
        requestMethod = "POST"
        connectTimeout = TIMEOUT_MS
        readTimeout = TIMEOUT_MS
        doOutput = true
        setFixedLengthStreamingMode(0)
      }
      connection.outputStream.close()
      connection.responseCode in 200..299
    } catch (e: IOException) {
      Log.w(TAG, "Home server not reached", e)
      false
    } finally {
      connection?.disconnect()
    }
  }

  /** Once per rest, for the start times. */
  private fun tell(what: String) {
    if (told != what) TvScreenWatch.note(what)
    told = what
  }

  private fun dropRetry() {
    retry?.let { main.removeCallbacks(it) }
    retry = null
  }
}
