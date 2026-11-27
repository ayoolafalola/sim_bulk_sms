package app.sim_bulk_sms.bridge;

import android.content.Context;
import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;

/**
 * Serves "app.sim_bulk_sms/send_service" on every Flutter engine, including the
 * one firebase_messaging starts for a push while the app is closed. The app
 * module sets {@link #host} in its Application, before any engine exists.
 */
public final class SendServiceBridgePlugin implements FlutterPlugin, MethodChannel.MethodCallHandler {
    /** What the app does for each call (the app's SendService and WakeScheduler). */
    public interface Host {
        boolean startSend(Context ctx, int campaignId, Integer subscriptionId);
        boolean checkNow(Context ctx);
        boolean scheduleWake(Context ctx, Long at);
        boolean isRunning();
    }

    public static volatile Host host;

    private MethodChannel channel;
    private Context context;

    @Override
    public void onAttachedToEngine(FlutterPluginBinding binding) {
        context = binding.getApplicationContext();
        channel = new MethodChannel(binding.getBinaryMessenger(), "app.sim_bulk_sms/send_service");
        channel.setMethodCallHandler(this);
    }

    @Override
    public void onDetachedFromEngine(FlutterPluginBinding binding) {
        channel.setMethodCallHandler(null);
        channel = null;
        context = null;
    }

    @Override
    public void onMethodCall(MethodCall call, MethodChannel.Result result) {
        Host h = host;
        if (h == null || context == null) {
            result.error("no_host", "The send service is not available in this process.", null);
            return;
        }
        switch (call.method) {
            case "startSend": {
                Number id = call.argument("campaignId");
                Number sub = call.argument("subscriptionId");
                if (id == null) { result.error("bad_args", "campaignId is required.", null); return; }
                result.success(h.startSend(context, id.intValue(), sub == null ? null : sub.intValue()));
                break;
            }
            case "checkNow":
                result.success(h.checkNow(context));
                break;
            case "scheduleWake": {
                Number at = call.argument("at");
                result.success(h.scheduleWake(context, at == null ? null : at.longValue()));
                break;
            }
            case "isRunning":
                result.success(h.isRunning());
                break;
            default:
                result.notImplemented();
        }
    }
}
