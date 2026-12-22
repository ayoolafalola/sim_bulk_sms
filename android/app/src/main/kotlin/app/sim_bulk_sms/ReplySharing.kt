package app.sim_bulk_sms

import android.content.Context
import android.database.sqlite.SQLiteDatabase

/**
 * Whether an incoming text is worth waking [SendService] for: only on a phone
 * linked to an organisation (or to Contacts++'s own texts). Which texts are
 * really shared is decided in Dart (`InboundForwarder`), by the numbers texted
 * from this phone. Any doubt: not woken, and the next wake-up picks it up.
 */
object ReplySharing {
    private const val MIN_DIGITS = 7

    fun mayShare(ctx: Context, senders: List<String>): Boolean = try {
        val file = ctx.getDatabasePath("sim_bulk_sms.db")
        if (!file.exists()) false
        else SQLiteDatabase.openDatabase(file.path, null, SQLiteDatabase.OPEN_READONLY).use { db ->
            // MAX is NULL without a confirmed link, 1 when a whole SIM is shared.
            db.rawQuery("SELECT MAX(share_all) FROM org_links WHERE confirmed = 1", null).use { c ->
                c.moveToFirst() && !c.isNull(0) &&
                    // Named senders ("MTN") can't be replies to a number we texted.
                    (c.getInt(0) == 1 || senders.any { s -> s.count(Char::isDigit) >= MIN_DIGITS })
            }
        }
    } catch (e: Exception) { false }
}
