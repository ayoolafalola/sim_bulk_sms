package app.sim_bulk_sms

import android.app.Application
import android.content.Context
import app.sim_bulk_sms.bridge.SendServiceBridgePlugin

/** Runs first in every process start, including one started only to handle a push with the app closed. */
class MessagesApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        SendServiceBridgePlugin.host = SendServiceHost
    }
}

/** What the send_service_bridge plugin does on any engine. The store build has no send service. */
object SendServiceHost : SendServiceBridgePlugin.Host {
    override fun startSend(ctx: Context, campaignId: Int, subscriptionId: Int?): Boolean =
        !BuildConfig.STORE_BUILD && SendService.startSend(ctx, campaignId, subscriptionId)

    override fun checkNow(ctx: Context): Boolean = !BuildConfig.STORE_BUILD && SendService.startCheck(ctx)

    override fun scheduleWake(ctx: Context, at: Long?): Boolean = WakeScheduler.schedule(ctx, at)

    override fun isRunning(): Boolean = SendService.isRunning
}
