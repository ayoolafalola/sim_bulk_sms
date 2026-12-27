package app.sim_bulk_sms

import android.Manifest
import android.app.Activity
import android.app.PendingIntent
import android.content.*
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.telephony.SmsManager
import android.telephony.SubscriptionManager
import android.telephony.TelephonyManager
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.ConcurrentHashMap

/**
 * Direct SIM sending via SmsManager. Never reports success before a platform callback.
 * Phone numbers and bodies are never logged.
 *
 * Used by the app screen (with [activity], so it can ask for permissions) and by
 * [SendService]'s background engine (no activity: permission requests are refused).
 * Each instance only reports callbacks for the attempts it sent.
 */
class SmsBridge(context: Context, private val activity: Activity? = null) :
    MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    private val ctx: Context = context.applicationContext
    private val main = Handler(Looper.getMainLooper())
    private var sink: EventChannel.EventSink? = null
    private var pendingPermissionResult: MethodChannel.Result? = null

    private data class Op(val recipientId: Int, val parts: Int, var sentOk: Int = 0, var refused: Int = 0,
                          var code: Int = 0, var networkCode: Int = -1, val row: Uri? = null) // row: in the phone's message store
    private val ops = ConcurrentHashMap<Int, Op>() // attemptId -> sent-callback state, until sent or failed

    private val PARTS_WAIT_MS = 30_000L
    private val ACTION_SENT = "app.sim_bulk_sms.SMS_SENT"
    private val ACTION_DELIVERED = "app.sim_bulk_sms.SMS_DELIVERED"

    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(c: Context, i: Intent) {
            val attemptId = i.getIntExtra("attemptId", -1)
            val op = ops[attemptId] ?: return // unknown/finished attempt (e.g. after process death): ignore
            synchronized(op) {
                if (i.action == ACTION_SENT) {
                    if (resultCode == Activity.RESULT_OK) op.sentOk++
                    else {
                        if (op.refused++ == 0) {
                            op.code = resultCode; op.networkCode = i.getIntExtra("errorCode", -1)
                            // The other parts of a long text say whether some of it went; one that
                            // stays silent doesn't hold the result back for long.
                            if (op.parts > 1) main.postDelayed({ settle(attemptId, op) }, PARTS_WAIT_MS)
                        }
                    }
                    if (op.sentOk + op.refused >= op.parts) settle(attemptId, op)
                }
            }
        }
    }

    /**
     * Records a text once all its parts answered. One that went in part is
     * "partly_sent": the person may have some of it, so it isn't sent again by itself.
     */
    private fun settle(attemptId: Int, op: Op) = synchronized(op) {
        if (!ops.remove(attemptId, op)) return@synchronized // settled already
        if (op.refused == 0) {
            op.row?.let { MessageStore.markSent(ctx, it) }
            emit("sendSucceeded", op.recipientId, attemptId)
            return@synchronized
        }
        op.row?.let { MessageStore.markFailed(ctx, it, op.code) }
        val why = SendFailure.describe(op.code, op.networkCode)
        if (op.sentOk > 0) emit("sendFailed", op.recipientId, attemptId, "partly_sent",
            "${op.sentOk} of ${op.parts} parts were sent. $why")
        else emit("sendFailed", op.recipientId, attemptId, mapError(op.code), why)
    }

    init {
        // The PendingIntents carry a smsattempt:// data URI (to keep them unique), and an
        // IntentFilter without a matching data scheme rejects intents that have data.
        val f = IntentFilter().apply {
            addAction(ACTION_SENT); addDataScheme("smsattempt")
        }
        ContextCompat.registerReceiver(ctx, receiver, f, ContextCompat.RECEIVER_NOT_EXPORTED)
    }

    fun dispose() {
        CampaignDeliveryReports.unlisten(deliveries)
        runCatching { ctx.unregisterReceiver(receiver) }
    }

    /**
     * Delivery reports arrive through [CampaignDeliveryReceiver] and wait in
     * [CampaignDeliveryReports] until an app screen or send service is listening;
     * this passes the finished ones on. Each is passed on once, by one listener.
     */
    private val deliveries: () -> Unit = { main.post { flushDeliveries() } }

    private fun flushDeliveries() {
        if (sink == null) return
        for (d in CampaignDeliveryReports.takeFinished(ctx)) {
            if (d.delivered) emit("deliveryReported", d.recipientId, d.attemptId)
            else emit("deliveryFailed", d.recipientId, d.attemptId,
                d.status?.let { "not_delivered_$it" } ?: "not_delivered",
                DeliveryStatus.describe(d.status, d.format))
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getCapabilities" -> result.success(mapOf(
                "hasTelephony" to ctx.packageManager.hasSystemFeature(PackageManager.FEATURE_TELEPHONY),
                "sendSmsGranted" to has(Manifest.permission.SEND_SMS),
                // Listing SIMs needs the Phone permission; it's only used to *choose* a SIM.
                "activeSubscriptions" to subscriptions().size,
                "simReady" to simReady(),
                "isDefaultSms" to MessageStore.isDefault(ctx)))
            "requestPermissions" -> requestPermissions(result)
            "getSubscriptions" -> result.success(subscriptions())
            // The phone's IANA time zone ("Africa/Lagos"), for schedules set here.
            "timeZone" -> result.success(java.util.TimeZone.getDefault().id)
            "openComposer" -> openComposer(call, result)
            "sendTextMessage", "sendMultipartTextMessage" -> send(call, result)
            else -> result.notImplemented()
        }
    }

    private fun has(p: String) = ContextCompat.checkSelfPermission(ctx, p) == PackageManager.PERMISSION_GRANTED

    private fun requestPermissions(result: MethodChannel.Result) {
        val needed = listOf(Manifest.permission.SEND_SMS, Manifest.permission.READ_PHONE_STATE).filter { !has(it) }
        if (needed.isEmpty()) { result.success(true); return }
        val a = activity ?: run { result.success(false); return } // background: can't prompt
        pendingPermissionResult = result
        PermissionMemory.markAsked(a, *needed.toTypedArray())
        ActivityCompat.requestPermissions(a, needed.toTypedArray(), 7421)
    }

    /** Call from MainActivity.onRequestPermissionsResult. */
    fun onPermissionsResult(requestCode: Int) {
        if (requestCode != 7421) return
        pendingPermissionResult?.success(has(Manifest.permission.SEND_SMS)); pendingPermissionResult = null
        emit("permissionChanged", 0, 0)
    }

    /** Whether any SIM is inserted and ready. Needs no permission (unlike listing subscriptions). */
    private fun simReady(): Boolean {
        val tm = ctx.getSystemService(TelephonyManager::class.java) ?: return false
        if (tm.simState == TelephonyManager.SIM_STATE_READY) return true
        @Suppress("DEPRECATION")
        val slots = if (Build.VERSION.SDK_INT >= 30) tm.activeModemCount else tm.phoneCount
        for (slot in 0 until slots) {
            if (tm.getSimState(slot) == TelephonyManager.SIM_STATE_READY) return true
        }
        return false
    }

    private fun subscriptions(): List<Map<String, Any?>> {
        if (!has(Manifest.permission.READ_PHONE_STATE)) return emptyList()
        return try {
            val sm = ctx.getSystemService(SubscriptionManager::class.java)
            val usual = SubscriptionManager.getDefaultSmsSubscriptionId()
            sm.activeSubscriptionInfoList.orEmpty().map {
                mapOf("id" to it.subscriptionId, "slot" to it.simSlotIndex,
                      "label" to it.displayName?.toString(), "carrier" to it.carrierName?.toString(),
                      // The SIM's country ("ng"), to read local numbers that reach it.
                      "country" to it.countryIso?.takeIf { c -> c.isNotBlank() },
                      "isDefault" to (it.subscriptionId == usual))
            } // phone number deliberately not read
        } catch (e: SecurityException) { emptyList() }
    }

    /**
     * The SIM a text goes from, for reports: "SIM 1 · MTN NG". Without a SIM
     * chosen it is the phone's default SIM for texts. The SIM's own number is
     * never read.
     */
    private fun simLabel(subId: Int?): String? = runCatching {
        val id = subId ?: if (Build.VERSION.SDK_INT >= 22) SubscriptionManager.getDefaultSmsSubscriptionId() else -1
        val info = subscriptions().firstOrNull { it["id"] == id } // with the Phone permission
        val slot = (info?.get("slot") as? Int)
            ?: if (Build.VERSION.SDK_INT >= 29 && id >= 0) SubscriptionManager.getSlotIndex(id) else -1
        val tm = ctx.getSystemService(TelephonyManager::class.java)
        val carrier = (info?.get("carrier") as? String)?.trim()?.takeIf { it.isNotEmpty() }
            ?: (if (id >= 0 && Build.VERSION.SDK_INT >= 24) tm?.createForSubscriptionId(id) else tm)
                ?.simOperatorName?.trim()?.takeIf { it.isNotEmpty() }
        // The name given to the SIM in Settings, when it says more than "SIM 1" or the carrier.
        val name = (info?.get("label") as? String)?.trim()
            ?.takeIf { it.isNotEmpty() && !it.equals(carrier, true) && !Regex("(?i)sim ?\\d*").matches(it) }
        listOfNotNull(if (slot >= 0) "SIM ${slot + 1}" else null, carrier, name).joinToString(" · ").ifEmpty { null }
    }.getOrNull()

    private fun manager(subId: Int?): SmsManager {
        val base = if (Build.VERSION.SDK_INT >= 31) ctx.getSystemService(SmsManager::class.java)
                   else @Suppress("DEPRECATION") SmsManager.getDefault()
        if (subId == null) return base
        return if (Build.VERSION.SDK_INT >= 31) base.createForSubscriptionId(subId)
               else @Suppress("DEPRECATION") SmsManager.getSmsManagerForSubscriptionId(subId)
    }

    private fun pi(action: String, attemptId: Int, part: Int): PendingIntent {
        // Unique data URI => PendingIntents never collide (extras are ignored by equality).
        val i = Intent(action).setPackage(ctx.packageName)
            .setData(Uri.parse("smsattempt://$attemptId/$part/${action.substringAfterLast('.')}"))
            .putExtra("attemptId", attemptId)
        return PendingIntent.getBroadcast(ctx, 0, i, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
    }

    /** Delivery reports go to a receiver Android can wake, with what it needs to record them. */
    private fun deliveryPi(attemptId: Int, recipientId: Int, part: Int, parts: Int, row: Uri?): PendingIntent {
        val i = Intent(ctx, CampaignDeliveryReceiver::class.java).setAction(ACTION_DELIVERED)
            .setData(Uri.parse("smsattempt://$attemptId/$part/DELIVERED"))
            .putExtra("attemptId", attemptId).putExtra("recipientId", recipientId)
            .putExtra("part", part).putExtra("parts", parts).putExtra("row", row?.toString())
        return PendingIntent.getBroadcast(ctx, 0, i, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
    }

    private fun send(call: MethodCall, result: MethodChannel.Result) {
        val recipientId = call.argument<Int>("recipientId")!!
        val attemptId = call.argument<Int>("attemptId")!!
        val phone = call.argument<String>("phone")!!
        val body = call.argument<String>("body")!!
        val subId = call.argument<Int>("subscriptionId")
        if (!has(Manifest.permission.SEND_SMS)) { result.error("permission_denied", "SEND_SMS not granted", null); return }
        if (ops.containsKey(attemptId)) { result.error("duplicate_attempt", "Attempt already in flight", null); return }
        if (subId != null && subscriptions().none { it["id"] == subId }) {
            result.error("subscription_unavailable", "Selected SIM is unavailable; reselect a SIM", null); return
        }
        try {
            val mgr = manager(subId)
            val parts = mgr.divideMessage(body)
            // As the default messaging app, campaign texts go into the person's conversation too.
            val row = MessageStore.insertOutgoing(ctx, phone, body, subId)
            ops[attemptId] = Op(recipientId, parts.size, row = row)
            val sent = ArrayList<PendingIntent?>(); val deliv = ArrayList<PendingIntent?>()
            for (p in parts.indices) {
                sent.add(pi(ACTION_SENT, attemptId, p)); deliv.add(deliveryPi(attemptId, recipientId, p, parts.size, row))
            }
            emit("sendStarted", recipientId, attemptId)
            if (parts.size == 1) mgr.sendTextMessage(phone, null, body, sent[0], deliv[0])
            else mgr.sendMultipartTextMessage(phone, null, parts, sent, deliv)
            // Accepted by the API only; the outcome arrives via callbacks. The stored row's id
            // lets the app label this text in the person's conversation.
            result.success(mapOf("row" to row?.lastPathSegment?.toLongOrNull(), "sim" to simLabel(subId)))
        } catch (e: SecurityException) {
            ops.remove(attemptId)?.row?.let { MessageStore.markFailed(ctx, it, -1) }; result.error("permission_denied", "Security exception", null)
        } catch (e: IllegalArgumentException) {
            ops.remove(attemptId)?.row?.let { MessageStore.markFailed(ctx, it, -1) }; result.error("invalid_argument", "Invalid recipient or message", null)
        } catch (e: Exception) {
            ops.remove(attemptId)?.row?.let { MessageStore.markFailed(ctx, it, -1) }; result.error("send_exception", e.javaClass.simpleName, null)
        }
    }

    /**
     * Fallback when direct sending isn't allowed: opens the default Messages app
     * with the number and text filled in. The user taps Send there; Android does
     * not report whether they did, so the app asks afterwards. Returns false if
     * no Messages app can handle it. Needs no SMS permission.
     */
    private fun openComposer(call: MethodCall, result: MethodChannel.Result) {
        val a = activity ?: run { result.success(false); return }
        // One number, or several ("send to all at once"). Samsung's Messages app separates
        // recipients with commas; most others with semicolons.
        val phones = call.argument<List<String>>("phones") ?: listOfNotNull(call.argument<String>("phone"))
        if (phones.isEmpty()) { result.success(false); return }
        val sep = if (android.os.Build.MANUFACTURER.equals("samsung", ignoreCase = true)) "," else ";"
        val i = Intent(Intent.ACTION_SENDTO, Uri.parse("smsto:" + phones.joinToString(sep) { Uri.encode(it) }))
            .putExtra("sms_body", call.argument<String>("body") ?: "")
        // Never Messages++ itself: it's offered for texting a number too (and may
        // be the person's choice for it), so handing over would open it again.
        val target = android.provider.Telephony.Sms.getDefaultSmsPackage(a)?.takeIf { it != a.packageName }
            ?: a.packageManager.queryIntentActivities(i, 0)
                .map { it.activityInfo.packageName }
                .firstOrNull { it != a.packageName }
        if (target == null) { result.success(false); return }
        try {
            a.startActivity(i.setPackage(target)); result.success(true)
        } catch (e: ActivityNotFoundException) {
            result.success(false)
        }
    }

    private fun mapError(code: Int) = when (code) {
        SmsManager.RESULT_ERROR_GENERIC_FAILURE -> "generic_failure"
        SmsManager.RESULT_ERROR_NO_SERVICE -> "no_service"
        SmsManager.RESULT_ERROR_NULL_PDU -> "null_pdu"
        SmsManager.RESULT_ERROR_RADIO_OFF -> "radio_off"
        else -> "error_$code"
    }

    private fun emit(type: String, recipientId: Int, attemptId: Int, code: String? = null, msg: String? = null) {
        main.post { sink?.success(mapOf("type" to type, "recipientId" to recipientId,
            "attemptId" to attemptId, "errorCode" to code, "errorMessage" to msg)) }
    }

    override fun onListen(args: Any?, events: EventChannel.EventSink?) {
        sink = events
        CampaignDeliveryReports.listen(deliveries)
        flushDeliveries() // reports that came while nothing was listening
    }
    override fun onCancel(args: Any?) { sink = null; CampaignDeliveryReports.unlisten(deliveries) }
}
