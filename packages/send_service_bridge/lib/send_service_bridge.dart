/// Channel served by `SendServiceBridgePlugin` on every Flutter engine:
/// `startSend`, `checkNow`, `scheduleWake` and `isRunning`. The work itself is
/// done by the app (`SendServiceHost`), which registers when the process starts.
const sendServiceChannel = 'app.sim_bulk_sms/send_service';
