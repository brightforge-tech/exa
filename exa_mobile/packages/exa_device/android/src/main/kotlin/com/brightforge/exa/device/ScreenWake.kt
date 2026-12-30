package com.brightforge.exa.device

import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.os.PowerManager
import android.util.Log

/**
 * Gets the phone ready for a scheduled run that works on the screen: the
 * screen on, past a lock screen that needs no PIN, and kept on while the
 * run works.
 *
 * A job at 7pm finds the screen off. The accessibility service cannot read
 * or drive anything then, and every screen step of the run failed. This is
 * called before each of those steps: the first one wakes the phone, the
 * rest only keep it awake. [release] lets it sleep again when the run is
 * done, and locks the phone again if this is what woke it, so the phone is
 * not left unlocked on the desk showing whatever the run opened.
 *
 * A lock that needs the PIN, pattern or a fingerprint is never got round:
 * the run is told the phone is locked and reports that.
 */
object ScreenWake {
    private const val TAG = "ExaScreenWake"

    /** How long one call keeps the screen on; each screen step renews it. */
    private const val HOLD_MS = 3 * 60_000L

    private var wakeLock: PowerManager.WakeLock? = null

    /** Whether the screen was off when this run first woke it. */
    @Volatile
    private var wokeIt = false

    @Suppress("DEPRECATION")
    fun wake(context: Context): Map<String, Any?> {
        val app = context.applicationContext
        val power = app.getSystemService(PowerManager::class.java)
            ?: return mapOf("ok" to false, "error" to "The screen could not be turned on.")
        val keyguard = app.getSystemService(KeyguardManager::class.java)
        try {
            synchronized(this) {
                if (!power.isInteractive) wokeIt = true
                val lock = wakeLock ?: power.newWakeLock(
                    PowerManager.SCREEN_BRIGHT_WAKE_LOCK or
                        PowerManager.ACQUIRE_CAUSES_WAKEUP,
                    "exa:screen-run",
                ).also {
                    it.setReferenceCounted(false)
                    wakeLock = it
                }
                // Not reference counted: acquiring again only moves the
                // timeout, so a long run stays awake step by step and a run
                // that dies lets go on its own.
                lock.acquire(HOLD_MS)
            }
        } catch (e: Exception) {
            Log.w(TAG, "Could not wake the screen", e)
            return mapOf("ok" to false, "error" to "The screen could not be turned on.")
        }
        if (!waitFor(3_000) { power.isInteractive }) {
            return mapOf("ok" to false, "error" to "The screen did not turn on.")
        }
        if (keyguard == null || !keyguard.isKeyguardLocked) return mapOf("ok" to true)
        if (keyguard.isDeviceLocked) {
            return mapOf(
                "ok" to false,
                "error" to "The phone is locked with a PIN, pattern or fingerprint, " +
                    "so Exa cannot use other apps until it is unlocked. Nothing " +
                    "on screen was read or changed.",
            )
        }
        // A lock screen with nothing to enter (a swipe, or one Smart Lock
        // is holding open) is dismissed the way an alarm app does it.
        try {
            app.startActivity(
                Intent(app, KeyguardDismissActivity::class.java).addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or
                        Intent.FLAG_ACTIVITY_NO_ANIMATION or
                        Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS,
                ),
            )
        } catch (e: Exception) {
            Log.w(TAG, "Could not open the unlock screen", e)
        }
        if (!waitFor(5_000) { !keyguard.isKeyguardLocked }) {
            return mapOf(
                "ok" to false,
                "error" to "The screen is on but the lock screen would not go away, " +
                    "so Exa cannot use other apps right now.",
            )
        }
        // The lock screen animates away; give the app behind it a moment.
        Thread.sleep(400)
        return mapOf("ok" to true)
    }

    /** Lets the screen sleep again, and locks the phone if [wake] woke it. */
    fun release(): Map<String, Any?> {
        val relock: Boolean
        synchronized(this) {
            try {
                wakeLock?.let { if (it.isHeld) it.release() }
            } catch (e: Exception) {
                Log.w(TAG, "Could not release the wake lock", e)
            }
            relock = wokeIt
            wokeIt = false
        }
        if (relock) ExaAccessibilityService.instance?.global("lock")
        return mapOf("ok" to true)
    }

    private fun waitFor(timeoutMs: Long, condition: () -> Boolean): Boolean {
        val until = System.currentTimeMillis() + timeoutMs
        while (true) {
            if (condition()) return true
            if (System.currentTimeMillis() >= until) return false
            Thread.sleep(100)
        }
    }
}
