package app.sim_bulk_sms

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat

/** Ongoing "sending" notification for the foreground service (with Pause), and result notifications (with Resume after a pause). */
object Notifications {
    /** True when the user turned off the "Messages" category (new-text notifications) in system settings. */
    fun messagesChannelOff(ctx: Context): Boolean {
        if (Build.VERSION.SDK_INT < 26) return false
        val ch = ctx.getSystemService(NotificationManager::class.java).getNotificationChannel(CH_MESSAGES) ?: return false
        return ch.importance == NotificationManager.IMPORTANCE_NONE
    }

    /** Messages++ green: tints the status-bar icon on the notification. */
    private val BRAND = 0xFF1B6B5A.toInt()

    private const val CH_SENDING = "sending"
    private const val CH_RESULTS = "results"
    private const val CH_MESSAGES = "messages"
    const val EXTRA_THREAD = "openThread"
    const val ONGOING_ID = 4201
    /** Pause / Resume on the sending and result notifications, handled by [SendService]. */
    const val ACTION_PAUSE = "app.sim_bulk_sms.PAUSE"
    const val ACTION_RESUME = "app.sim_bulk_sms.RESUME"
    const val EXTRA_CAMPAIGN = "campaignId"
    /** The result notification a Resume tap came from, so it can be dismissed. */
    const val EXTRA_NOTIFICATION = "notificationId"
    private var nextResultId = 5000

    fun ensureChannels(ctx: Context) {
        if (Build.VERSION.SDK_INT < 26) return
        val nm = ctx.getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel(CH_SENDING, "Sending", NotificationManager.IMPORTANCE_LOW)
            .apply { description = "Shown while a campaign is being sent" })
        nm.createNotificationChannel(NotificationChannel(CH_MESSAGES, "Messages", NotificationManager.IMPORTANCE_HIGH)
            .apply { description = "Texts you receive" })
        nm.createNotificationChannel(NotificationChannel(CH_RESULTS, "Campaign results", NotificationManager.IMPORTANCE_DEFAULT)
            .apply { description = "When a send finishes or stops, or a scheduled campaign is due" })
    }

    private fun openApp(ctx: Context): PendingIntent? {
        val i = ctx.packageManager.getLaunchIntentForPackage(ctx.packageName) ?: return null
        return PendingIntent.getActivity(ctx, 0, i, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
    }

    /** [pauseCampaignId]: that campaign's texts are going out, so offer Pause. */
    fun ongoing(ctx: Context, title: String, text: String?, done: Int, total: Int, pauseCampaignId: Int? = null): Notification =
        NotificationCompat.Builder(ctx, CH_SENDING)
            .setSmallIcon(R.drawable.ic_stat_messages)
            .setColor(BRAND)
            .setContentTitle(title)
            .setContentText(text)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setProgress(total, done, total == 0)
            .setContentIntent(openApp(ctx))
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .apply {
                if (pauseCampaignId != null && pauseCampaignId > 0) {
                    // A plain service start: the service is already running in the foreground.
                    val i = Intent(ctx, SendService::class.java).setAction(ACTION_PAUSE)
                        .putExtra(EXTRA_CAMPAIGN, pauseCampaignId)
                    addAction(NotificationCompat.Action.Builder(android.R.drawable.ic_media_pause, "Pause",
                        PendingIntent.getService(ctx, pauseCampaignId, i,
                            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))
                        .setShowsUserInterface(false)
                        .build())
                }
            }
            .build()

    fun updateOngoing(ctx: Context, title: String, text: String?, done: Int, total: Int, pauseCampaignId: Int? = null) =
        post(ctx, ONGOING_ID, ongoing(ctx, title, text, done, total, pauseCampaignId))

    /** [resumeCampaignId]: you paused that campaign, so offer Resume (sends the rest in the background). */
    fun result(ctx: Context, title: String, text: String, resumeCampaignId: Int? = null) {
        ensureChannels(ctx) // may be called from a receiver before the service ever ran
        val id = nextResultId++
        post(ctx, id,
        NotificationCompat.Builder(ctx, CH_RESULTS)
            .setSmallIcon(R.drawable.ic_stat_messages)
            .setColor(BRAND)
            .setContentTitle(title)
            .setContentText(text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setAutoCancel(true)
            .setContentIntent(openApp(ctx))
            .apply {
                if (resumeCampaignId != null && resumeCampaignId > 0 && !BuildConfig.STORE_BUILD) {
                    val i = Intent(ctx, SendService::class.java).setAction(ACTION_RESUME)
                        .putExtra(EXTRA_CAMPAIGN, resumeCampaignId).putExtra(EXTRA_NOTIFICATION, id)
                    val flags = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
                    // Tapping a notification action may start a foreground service from the background.
                    val pi = if (Build.VERSION.SDK_INT >= 26) PendingIntent.getForegroundService(ctx, id, i, flags)
                        else PendingIntent.getService(ctx, id, i, flags)
                    addAction(NotificationCompat.Action.Builder(android.R.drawable.ic_media_play, "Resume", pi)
                        .setShowsUserInterface(false)
                        .build())
                }
            }
            .build())
    }

    fun cancelResult(ctx: Context, id: Int) = runCatching { NotificationManagerCompat.from(ctx).cancel(id) }

    /** Stable id per conversation, so new texts update one notification. */
    fun messageId(threadId: Long) = 100_000 + (threadId % 1_000_000).toInt()

    /** An incoming text; tapping opens that conversation. */
    const val KEY_REPLY = "reply"

    /** Notification actions (Reply / Mark as read) for a conversation. */
    private fun action(ctx: Context, action: String, threadId: Long, address: String, subId: Int, mutable: Boolean): PendingIntent =
        PendingIntent.getBroadcast(
            ctx, messageId(threadId) * 4 + (if (action == NotificationActionReceiver.ACTION_REPLY) 1 else 2),
            android.content.Intent(ctx, NotificationActionReceiver::class.java).setAction(action)
                .putExtra(EXTRA_THREAD, threadId).putExtra("address", address).putExtra("subId", subId),
            PendingIntent.FLAG_UPDATE_CURRENT or
                (if (mutable && Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else PendingIntent.FLAG_IMMUTABLE))

    fun incoming(ctx: Context, threadId: Long, sender: String, body: String, address: String = sender, subId: Int = -1) {
        ensureChannels(ctx)
        val open = ctx.packageManager.getLaunchIntentForPackage(ctx.packageName)
            ?.putExtra(EXTRA_THREAD, threadId)
            ?.addFlags(android.content.Intent.FLAG_ACTIVITY_SINGLE_TOP)
        val pi = open?.let {
            PendingIntent.getActivity(ctx, messageId(threadId), it, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        }
        val me = androidx.core.app.Person.Builder().setName("You").build()
        val them = androidx.core.app.Person.Builder().setName(sender).build()
        post(ctx, messageId(threadId), NotificationCompat.Builder(ctx, CH_MESSAGES)
            .setSmallIcon(R.drawable.ic_stat_messages)
            .setColor(BRAND)
            .setStyle(NotificationCompat.MessagingStyle(me).addMessage(body, System.currentTimeMillis(), them))
            .setContentTitle(sender)
            .setContentText(body)
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setAutoCancel(true)
            .setContentIntent(pi)
            .addAction(NotificationCompat.Action.Builder(android.R.drawable.ic_menu_send, "Reply",
                action(ctx, NotificationActionReceiver.ACTION_REPLY, threadId, address, subId, mutable = true))
                .addRemoteInput(androidx.core.app.RemoteInput.Builder(KEY_REPLY).setLabel("Reply").build())
                .setSemanticAction(NotificationCompat.Action.SEMANTIC_ACTION_REPLY)
                .setShowsUserInterface(false)
                .build())
            .addAction(NotificationCompat.Action.Builder(android.R.drawable.ic_menu_view, "Mark as read",
                action(ctx, NotificationActionReceiver.ACTION_MARK_READ, threadId, address, subId, mutable = false))
                .setSemanticAction(NotificationCompat.Action.SEMANTIC_ACTION_MARK_AS_READ)
                .setShowsUserInterface(false)
                .build())
            .build())
    }

    fun cancel(ctx: Context, threadId: Long) =
        runCatching { NotificationManagerCompat.from(ctx).cancel(messageId(threadId)) }

    private fun post(ctx: Context, id: Int, n: Notification) {
        // Without notification permission (Android 13+) this is silently skipped.
        try { NotificationManagerCompat.from(ctx).notify(id, n) } catch (e: SecurityException) { /* no notification permission */ }
    }
}
