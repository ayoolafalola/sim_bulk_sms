package app.sim_bulk_sms

import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.Process
import android.os.SystemClock
import android.util.Log
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.ConcurrentLinkedQueue

/**
 * Foreground service that does all Android sending: manual sends and scheduled
 * runs. It hosts a headless Flutter engine running `backgroundMain` (Dart),
 * which uses the same queue, state machine and scheduler as the app screen.
 * Jobs requested while it runs are queued; Dart takes them one at a time and
 * asks to finish when the queue is empty.
 *
 * Staying alive: if Android kills the process mid-work, START_REDELIVER_INTENT
 * restarts the service with the jobs it had been given (START_STICKY's restart,
 * without losing queued sends), and Dart's start-up carries on with campaigns
 * that were cut off. If Android won't restart it, the guard alarm
 * ([WakeScheduler.guard]) or the next reboot does. A stall (no word from Dart
 * for [STALL_MS]) restarts the engine instead of running forever.
 */
class SendService : Service() {
    companion object {
        private const val EXTRA_CAMPAIGN = "campaignId"
        private const val EXTRA_SUB = "subscriptionId"
        private const val EXTRA_REPLIES = "replies"
        /** No call from Dart for this long: the engine is stuck; stop and start again. */
        private const val STALL_MS = 30L * 60 * 1000
        private const val WATCH_EVERY_MS = 60L * 1000
        /** Wake lock timeout, renewed by the watchdog while Dart is alive. */
        private const val WAKE_MS = 40L * 60 * 1000
        /** Guard alarm distance while working, and the retry after a refused or stalled start. */
        private const val GUARD_MS = 10L * 60 * 1000
        private const val RETRY_MS = 60L * 1000
        /** How long Dart has to close its database after "finish", before the engine goes anyway. */
        private const val CLOSE_MS = 15L * 1000
        /** When Dart says it can't work now: the next start, and how often that is said. */
        private const val FAILED_RETRY_MS = 5L * 60 * 1000
        private const val FAILED_NOTICE_MS = 6L * 60 * 60 * 1000
        /** Sends asked for that a failed run never took: the next run gets them. */
        private val kept = ConcurrentLinkedQueue<Map<String, Any?>>()
        private var lastFailedNotice = 0L
        /** Runs in a row that couldn't start. */
        private var failures = 0

        @Volatile var isRunning = false
            private set

        fun startSend(ctx: Context, campaignId: Int, subscriptionId: Int?) = start(ctx,
            Intent(ctx, SendService::class.java).putExtra(EXTRA_CAMPAIGN, campaignId)
                .putExtra(EXTRA_SUB, subscriptionId ?: -1))

        fun startCheck(ctx: Context) = start(ctx, Intent(ctx, SendService::class.java))

        /** A text arrived that may be a reply to share: an ordinary check, which shares replies first. */
        fun startReplies(ctx: Context) = start(ctx, Intent(ctx, SendService::class.java).putExtra(EXTRA_REPLIES, true))

        private fun start(ctx: Context, i: Intent): Boolean = try {
            ContextCompat.startForegroundService(ctx, i); true
        } catch (e: Exception) {
            // e.g. ForegroundServiceStartNotAllowedException when not allowed from the background
            Log.w("SimBulkSms", "Could not start SendService: ${e.javaClass.simpleName}"); false
        }
    }

    private val main = Handler(Looper.getMainLooper())
    private val jobs = ConcurrentLinkedQueue<Map<String, Any?>>()
    /** Checks asked for since the service started; Dart looks for sign-in codes mid-campaign when it grows. */
    private var checksAsked = 0
    private var engine: FlutterEngine? = null
    private var sms: SmsBridge? = null
    private var wakeLock: PowerManager.WakeLock? = null
    /** Dart's side of "app.sim_bulk_sms/background_service", for passing on Pause taps. */
    private var control: MethodChannel? = null
    /** Campaigns whose Pause was tapped: no second Pause button until they stop. */
    private val pausing = mutableSetOf<Int>()
    private var lastActivity = 0L // elapsedRealtime of Dart's last call
    private var lastGuard = 0L
    /** Dart has finished and is closing its database ("stopped" follows). */
    private var closing = false
    private val closed = Runnable {
        if (closing) {
            closing = false
            // A job can arrive meanwhile: then start a fresh engine for it.
            if (jobs.isEmpty()) shutdown(clean = true) else restartEngine()
        }
    }
    private val watchdog = object : Runnable {
        override fun run() {
            if (SystemClock.elapsedRealtime() - lastActivity > STALL_MS) {
                Log.w("SimBulkSms", "SendService stalled: restarting")
                shutdown(clean = false)
                return
            }
            wakeLock?.acquire(WAKE_MS) // not reference counted: moves the timeout forward
            main.postDelayed(this, WATCH_EVERY_MS)
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == Notifications.ACTION_PAUSE) return pause(intent, startId)
        // Resume from a result notification: an ordinary send job (below); that notification goes.
        intent?.getIntExtra(Notifications.EXTRA_NOTIFICATION, -1)?.takeIf { it >= 0 }
            ?.let { Notifications.cancelResult(this, it) }
        Notifications.ensureChannels(this)
        // A reply during a send keeps that send's notification.
        val replies = intent?.getBooleanExtra(EXTRA_REPLIES, false) == true
        val title = if (replies && engine != null && lastTitle.isNotEmpty()) lastTitle else getString(R.string.app_name)
        try {
            ServiceCompat.startForeground(this, Notifications.ONGOING_ID,
                Notifications.ongoing(this, title, if (replies) "Checking new messages…" else "Preparing to send…", 0, 0),
                if (Build.VERSION.SDK_INT >= 34) ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE else 0)
        } catch (e: Exception) {
            // Android 12+ may refuse when restarting after the process was killed in the background.
            // An exact alarm is allowed to start it: try again shortly.
            Log.w("SimBulkSms", "SendService could not go foreground: ${e.javaClass.simpleName}")
            WakeScheduler.guard(this, System.currentTimeMillis() + RETRY_MS)
            if (engine == null) stopSelf()
            return START_NOT_STICKY
        }
        isRunning = true
        WakeScheduler.setBusy(this, true)
        val cid = intent?.getIntExtra(EXTRA_CAMPAIGN, -1) ?: -1
        if (engine == null) while (true) jobs.add(kept.poll() ?: break)
        jobs.add(if (cid > 0) {
            val sub = intent?.getIntExtra(EXTRA_SUB, -1) ?: -1
            mapOf("campaignId" to cid, "subscriptionId" to (if (sub >= 0) sub else null))
        } else {
            checksAsked++
            mapOf("check" to true)
        })
        if (engine == null) startEngine()
        touch()
        return START_REDELIVER_INTENT
    }

    /**
     * Pause tapped on the sending notification: Dart pauses the campaign (as the app's Pause button
     * does), and the sender stops after the current message. Never queued or redelivered: a tap
     * after the service has gone does nothing.
     */
    private fun pause(intent: Intent, startId: Int): Int {
        val id = intent.getIntExtra(Notifications.EXTRA_CAMPAIGN, -1)
        val ch = control
        if (engine == null || ch == null || id <= 0) {
            if (engine == null) stopSelf(startId)
            return START_NOT_STICKY
        }
        pausing.add(id)
        ch.invokeMethod("pause", mapOf("campaignId" to id))
        Notifications.updateOngoing(this, lastTitle, "Pausing after this message…", lastDone, lastTotal)
        return START_NOT_STICKY
    }

    private var lastTitle = ""
    private var lastDone = 0
    private var lastTotal = 0

    /** Dart is alive: reset the stall clock and move the guard alarm forward (at most once a minute). */
    private fun touch() {
        lastActivity = SystemClock.elapsedRealtime()
        val now = System.currentTimeMillis()
        if (now - lastGuard > RETRY_MS) {
            lastGuard = now
            WakeScheduler.guard(this, now + GUARD_MS)
        }
    }

    private fun startEngine() {
        wakeLock = getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "SimBulkSms:send").apply {
                setReferenceCounted(false)
                acquire(WAKE_MS)
            }
        lastActivity = SystemClock.elapsedRealtime()
        main.postDelayed(watchdog, WATCH_EVERY_MS)

        val loader = FlutterInjector.instance().flutterLoader()
        loader.startInitialization(applicationContext)
        loader.ensureInitializationComplete(applicationContext, null)
        val e = FlutterEngine(applicationContext) // registers plugins (sqflite) automatically
        val messenger = e.dartExecutor.binaryMessenger
        val b = SmsBridge(this)
        sms = b
        MethodChannel(messenger, "app.sim_bulk_sms/sms_methods").setMethodCallHandler(b)
        EventChannel(messenger, "app.sim_bulk_sms/sms_events").setStreamHandler(b)
        // Reading the inbox, to share replies; the rest of this channel needs the app screen.
        MethodChannel(messenger, "app.sim_bulk_sms/messages").setMethodCallHandler { call, result ->
            when (call.method) {
                "isDefault" -> result.success(MessageStore.isDefault(this))
                "conversations" -> read(result) { MessageStore.conversations(this) }
                "messages" -> read(result) {
                    MessageStore.messages(this, call.argument<Number>("threadId")!!.toLong(), call.argument<Int>("limit") ?: 200)
                }
                else -> result.notImplemented()
            }
        }
        val ch = MethodChannel(messenger, "app.sim_bulk_sms/background_service")
        control = ch
        ch.setMethodCallHandler { call, result ->
            touch()
            when (call.method) {
                "takeJob" -> result.success(jobs.poll())
                "checksAsked" -> result.success(checksAsked)
                "progress" -> {
                    lastTitle = call.argument<String>("title") ?: getString(R.string.app_name)
                    lastDone = call.argument<Int>("done") ?: 0
                    lastTotal = call.argument<Int>("total") ?: 0
                    val cid = call.argument<Int>("campaignId")
                    if (cid == null) pausing.clear() // that send has stopped (or not started)
                    if (cid != null && cid in pausing) {
                        Notifications.updateOngoing(this, lastTitle, "Pausing after this message…", lastDone, lastTotal)
                    } else {
                        Notifications.updateOngoing(this, lastTitle, call.argument<String>("text"), lastDone, lastTotal, cid)
                    }
                    result.success(null)
                }
                "notifyResult" -> {
                    Notifications.result(this, call.argument<String>("title") ?: getString(R.string.app_name),
                        call.argument<String>("text") ?: "", call.argument<Int>("resumeCampaignId"))
                    result.success(null)
                }
                "scheduleWake" -> result.success(WakeScheduler.schedule(this, call.argument<Number>("at")?.toLong()))
                "finish" -> if (jobs.isEmpty()) {
                    closing = true
                    main.postDelayed(closed, CLOSE_MS)
                    result.success(true)
                } else result.success(false)
                "stopped" -> {
                    result.success(null)
                    main.removeCallbacks(closed)
                    main.post(closed)
                }
                "failed" -> {
                    result.success(null)
                    main.post { failed() }
                }
                else -> result.notImplemented()
            }
        }
        engine = e
        e.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint(
            loader.findAppBundlePath(), "package:sim_bulk_sms/background/background_main.dart", "backgroundMain"))
    }

    /** Reads off the main thread; the answer goes back on it. */
    private fun <T> read(result: MethodChannel.Result, work: () -> T) {
        Thread {
            try { val v = work(); main.post { result.success(v) } }
            catch (e: Exception) { main.post { result.error("failed", e.javaClass.simpleName, null) } }
        }.start()
    }

    /** Dart can't do its work now (e.g. its database won't open): stop, keep the sends, try again soon. */
    private fun failed() {
        if (engine == null) return
        kept.addAll(jobs.filter { it["campaignId"] != null })
        val now = SystemClock.elapsedRealtime()
        if (lastFailedNotice == 0L || now - lastFailedNotice > FAILED_NOTICE_MS) {
            lastFailedNotice = now
            Notifications.result(this, "Texts are waiting",
                "Sending couldn't start. It is tried again every few minutes; opening ${getString(R.string.app_name)} can help.")
        }
        shutdown(clean = false, retryMs = FAILED_RETRY_MS)
        // An engine that ended in the middle of a change (the app swiped away) leaves the database
        // locked for as long as this process lives. Waiting didn't help, so end the process, unless
        // someone is looking at the app: the guard alarm above starts a fresh one.
        if (++failures >= 2 && !MainActivity.onScreen) main.postDelayed({
            if (!MainActivity.onScreen && !isRunning) Process.killProcess(Process.myPid())
        }, 1000)
    }

    /** Dart has stopped (it was told to finish), but new jobs came in: run them in a new engine. */
    private fun restartEngine() {
        main.removeCallbacks(watchdog)
        main.removeCallbacks(closed); closing = false
        sms?.dispose(); sms = null
        control = null; pausing.clear()
        engine?.destroy(); engine = null
        wakeLock?.let { if (it.isHeld) it.release() }; wakeLock = null
        startEngine()
    }

    /**
     * [clean]: Dart finished its queue, so the safety net comes off. Otherwise (stalled, or
     * stopped by the system while working) the guard alarm starts it again shortly, and Dart's
     * start-up carries on with what was cut off.
     */
    private fun shutdown(clean: Boolean, retryMs: Long = RETRY_MS) {
        main.removeCallbacks(watchdog)
        main.removeCallbacks(closed); closing = false
        sms?.dispose(); sms = null
        control = null; pausing.clear()
        engine?.destroy(); engine = null
        wakeLock?.let { if (it.isHeld) it.release() }; wakeLock = null
        isRunning = false
        if (clean) {
            failures = 0
            WakeScheduler.cancelGuard(this)
            WakeScheduler.setBusy(this, false)
        } else {
            WakeScheduler.guard(this, System.currentTimeMillis() + retryMs)
        }
        jobs.clear()
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun onDestroy() {
        if (engine != null) shutdown(clean = false)
        isRunning = false
        super.onDestroy()
    }
}
