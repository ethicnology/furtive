package com.ethicnology.furtive

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.app.KeyguardManager
import android.content.Intent
import android.location.LocationManager
import android.provider.Settings
import android.os.Build
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

// Dart reads this once at startup (see lib/core/facades/process_exit_facade.dart)
// to find out why the previous process instance disappeared. Purely
// diagnostic: geolocator's foreground service dies with the app process (it
// has no independent survival mechanism — see AUDIT-2026-07.md §1/§2), so
// this cannot bring tracking back on its own. What it *does* do is tell
// apart, in the user-shareable log file, an OS/OEM battery-manager kill
// (LOW_MEMORY, SIGNALED, FREEZER) from the user deliberately stopping the
// app (USER_REQUESTED — Android 13+'s foreground-service Task Manager) —
// turning "my recording died for no reason" bug reports into something
// diagnosable instead of a shrug. See AUDIT-2026-07.md §1.2 [P2-e].
private const val DIAGNOSTICS_CHANNEL = "app.furtive/diagnostics"

// Dart calls this to toggle whether MainActivity may show on top of the lock
// screen. The manifest keeps it hidden until Dart reports the live map
// is the only top page in an opted-in recording.
// Purely a window-visibility flag — unrelated to the "activity killed on
// unlock" bug (see AUDIT-2026-07.md §1: that was a resume-ordering bug, not
// this attribute) and to process survival (§2).
private const val LOCK_SCREEN_CHANNEL = "app.furtive/lock_screen"

// Device heading (which way the phone points), streamed to Dart so the map's
// location puck can face the right way. An EventChannel rather than a
// MethodChannel because this is a continuous sensor feed, and the companion
// MethodChannel below carries the position the magnetic-to-true-north
// correction needs. See CompassStreamHandler for why this is not a package.
private const val COMPASS_EVENT_CHANNEL = "app.furtive/compass"
private const val COMPASS_METHOD_CHANNEL = "app.furtive/compass_control"

class MainActivity : FlutterActivity() {
    private var compassHandler: CompassStreamHandler? = null
    private var channelMessenger: BinaryMessenger? = null
    private val keyguard by lazy { getSystemService(KeyguardManager::class.java) }
    private var pendingUnlock: MethodChannel.Result? = null
    private var showWhenLockedRequested = false
    private var legacyUnlock = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        channelMessenger = messenger
        val compass = CompassStreamHandler(this)
        compassHandler = compass
        EventChannel(messenger, COMPASS_EVENT_CHANNEL)
            .setStreamHandler(compass)
        MethodChannel(messenger, COMPASS_METHOD_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "updatePosition" -> {
                        val latitude = call.argument<Double>("latitude")
                        val longitude = call.argument<Double>("longitude")
                        val altitude = call.argument<Double>("altitude") ?: 0.0
                        if (latitude == null || longitude == null) {
                            result.error("bad_args", "expected latitude/longitude", null)
                        } else if (
                            !latitude.isFinite() || !longitude.isFinite() || !altitude.isFinite() ||
                            latitude !in -90.0..90.0 || longitude !in -180.0..180.0
                        ) {
                            result.error("bad_args", "coordinates out of range", null)
                        } else {
                            compass.updatePosition(latitude, longitude, altitude)
                            result.success(null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(messenger, DIAGNOSTICS_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "lastExitReason" -> result.success(lastExitReason())
                    "locationProviders" -> result.success(locationProviders())
                    "openLocationSettings" -> result.success(openLocationSettings())
                    else -> result.notImplemented()
                }
            }
        MethodChannel(messenger, LOCK_SCREEN_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setShowWhenLocked" -> {
                        val enabled = call.arguments as? Boolean
                        if (enabled == null) {
                            result.error("bad_args", "expected a bool", null)
                        } else {
                            showWhenLockedRequested = enabled
                            setShowWhenLockedCompat(enabled && !legacyUnlock)
                            result.success(null)
                        }
                    }
                    "unlockForNavigation" -> unlockForNavigation(call.arguments == true, result)
                    else -> result.notImplemented()
                }
            }
    }

    override fun onDestroy() {
        pendingUnlock?.let { finishUnlock(it, false) }
        compassHandler?.stop()
        compassHandler = null
        channelMessenger?.let { messenger ->
            EventChannel(messenger, COMPASS_EVENT_CHANNEL).setStreamHandler(null)
            MethodChannel(messenger, COMPASS_METHOD_CHANNEL).setMethodCallHandler(null)
            MethodChannel(messenger, DIAGNOSTICS_CHANNEL).setMethodCallHandler(null)
            MethodChannel(messenger, LOCK_SCREEN_CHANNEL).setMethodCallHandler(null)
        }
        channelMessenger = null
        super.onDestroy()
    }

    private fun unlockForNavigation(prompt: Boolean, result: MethodChannel.Result) {
        val manager = keyguard
        when {
            manager == null -> result.success(false)
            runCatching { !manager.isKeyguardLocked }.getOrElse {
                result.success(false)
                return
            } -> {
                pendingUnlock?.let { finishUnlock(it, false) }
                authorizeNavigation(result)
            }
            !prompt || pendingUnlock != null -> result.success(false)
            Build.VERSION.SDK_INT < Build.VERSION_CODES.O -> {
                legacyUnlock = true
                runCatching { setShowWhenLockedCompat(false) }
                result.success(false)
            }
            else -> {
                pendingUnlock = result
                try {
                    manager.requestDismissKeyguard(this, object : KeyguardManager.KeyguardDismissCallback() {
                        override fun onDismissSucceeded() = finishUnlock(result, true)
                        override fun onDismissCancelled() = finishUnlock(result, false)
                        override fun onDismissError() = finishUnlock(result, false)
                    })
                } catch (_: RuntimeException) {
                    finishUnlock(result, false)
                }
            }
        }
    }

    private fun finishUnlock(result: MethodChannel.Result, unlocked: Boolean) {
        if (pendingUnlock !== result) return
        pendingUnlock = null
        if (unlocked) authorizeNavigation(result) else result.success(false)
    }

    private fun authorizeNavigation(result: MethodChannel.Result) {
        // Disarm before replying, in case the device is immediately relocked.
        showWhenLockedRequested = false
        result.success(runCatching { setShowWhenLockedCompat(false) }.isSuccess)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus && legacyUnlock && keyguard?.isKeyguardLocked == false) {
            legacyUnlock = false
            setShowWhenLockedCompat(showWhenLockedRequested)
        }
    }

    // Activity.setShowWhenLocked is API 27+. Use the window flag on API 24–26.
    @Suppress("DEPRECATION")
    private fun setShowWhenLockedCompat(enabled: Boolean) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            setShowWhenLocked(enabled)
        } else if (enabled) {
            window.addFlags(WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED)
        }
    }

    // Opens the system screen carrying the location toggle.
    //
    // The toggle this points at is not the one users reach for. Android's
    // per-app permission screen and the system location switch look alike and
    // are reached by similar paths, so "I granted location" and "location is
    // on" feel like the same statement and are not. Sending them to the right
    // screen is cheaper than describing where it is.
    private fun openLocationSettings(): Boolean = runCatching {
        startActivity(Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS))
        true
    }.getOrDefault(false)

    // What the platform says about location, through both the legacy
    // per-provider API that geolocator uses and the modern one that replaced
    // it. They can disagree: `isProviderEnabled(GPS_PROVIDER)` is the old
    // question, and Android has been migrating to FUSED_PROVIDER and
    // `isLocationEnabled()` for several releases. When a device reports
    // "location services disabled" to an app while the user sees the toggle
    // on, this is the measurement that says which API is lying.
    private fun locationProviders(): Map<String, Any?> {
        val manager = getSystemService(LocationManager::class.java)
            ?: return mapOf("available" to false)
        fun enabled(provider: String): Boolean? =
            runCatching { manager.isProviderEnabled(provider) }.getOrNull()
        return mapOf(
            "available" to true,
            "isLocationEnabled" to
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    manager.isLocationEnabled
                } else {
                    null
                },
            "gps" to enabled(LocationManager.GPS_PROVIDER),
            "network" to enabled(LocationManager.NETWORK_PROVIDER),
            "fused" to
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    enabled(LocationManager.FUSED_PROVIDER)
                } else {
                    null
                },
            "enabledProviders" to manager.getProviders(true).sorted(),
            "allProviders" to manager.allProviders.sorted(),
        )
    }

    // The most recently recorded reason this app's process went away, or
    // null if unavailable (API < 30, or the system hasn't recorded one yet
    // — e.g. the very first launch after install). Returned as a plain map
    // since that's what crosses a platform channel; see
    // ProcessExitFacade.lastExitReason on the Dart side for the typed view.
    private fun lastExitReason(): Map<String, Any?>? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return null
        val activityManager = getSystemService(ActivityManager::class.java) ?: return null
        val infos = activityManager.getHistoricalProcessExitReasons(
            /* packageName = */ null,
            /* pid = */ 0,
            /* maxNum = */ 1,
        )
        val info = infos.firstOrNull() ?: return null
        return mapOf(
            "reason" to info.reason,
            "description" to reasonName(info.reason),
            "timestampMillis" to info.timestamp,
            "importance" to info.importance,
        )
    }

    private fun reasonName(reason: Int): String = when (reason) {
        ApplicationExitInfo.REASON_ANR -> "ANR"
        ApplicationExitInfo.REASON_CRASH -> "CRASH"
        ApplicationExitInfo.REASON_CRASH_NATIVE -> "CRASH_NATIVE"
        ApplicationExitInfo.REASON_DEPENDENCY_DIED -> "DEPENDENCY_DIED"
        ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE -> "EXCESSIVE_RESOURCE_USAGE"
        ApplicationExitInfo.REASON_EXIT_SELF -> "EXIT_SELF"
        ApplicationExitInfo.REASON_FREEZER -> "FREEZER"
        ApplicationExitInfo.REASON_INITIALIZATION_FAILURE -> "INITIALIZATION_FAILURE"
        ApplicationExitInfo.REASON_LOW_MEMORY -> "LOW_MEMORY"
        ApplicationExitInfo.REASON_OTHER -> "OTHER"
        ApplicationExitInfo.REASON_PERMISSION_CHANGE -> "PERMISSION_CHANGE"
        ApplicationExitInfo.REASON_SIGNALED -> "SIGNALED"
        ApplicationExitInfo.REASON_UNKNOWN -> "UNKNOWN"
        ApplicationExitInfo.REASON_USER_REQUESTED -> "USER_REQUESTED"
        ApplicationExitInfo.REASON_USER_STOPPED -> "USER_STOPPED"
        else -> "UNRECOGNISED($reason)"
    }
}
