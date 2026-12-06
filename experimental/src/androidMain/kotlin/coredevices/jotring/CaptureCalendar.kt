package coredevices.jotring

import android.Manifest
import android.content.ContentValues
import android.content.Context
import android.content.pm.PackageManager
import android.provider.CalendarContract.Calendars
import android.provider.CalendarContract.Events
import androidx.core.content.ContextCompat
import java.util.UUID
import org.json.JSONObject

internal object CaptureCalendar {
    val permissions = arrayOf(Manifest.permission.READ_CALENDAR, Manifest.permission.WRITE_CALENDAR)

    @Synchronized fun device(ctx: Context): String {
        val prefs = ctx.book()
        return prefs.getString("calendar.device", null) ?: UUID.randomUUID().toString().also {
            check(prefs.edit().putString("calendar.device", it).commit())
        }
    }

    fun allowed(ctx: Context) = permissions.all {
        ContextCompat.checkSelfPermission(ctx, it) == PackageManager.PERMISSION_GRANTED
    }

    class NeedsAttention(message: String) : Exception(message)

    @Synchronized private fun write(ctx: Context, account: CloudAccount, plan: JSONObject) {
        check(CloudAccount.read(ctx)?.scope == account.scope && plan.getString("device") == device(ctx))
        val key = "calendar.saved.${account.owner}.${plan.getString("key")}"
        if (ctx.book().getBoolean(key, false)) return
        if (!allowed(ctx)) throw NeedsAttention("Enable Calendar in Cue Settings to save this event.")
        val resolver = ctx.contentResolver
        val uri = "cue://calendar/${plan.getString("key")}"
        // A process restart between the provider insert and the local commit must
        // acknowledge the existing row without inserting it again.
        val exists = resolver.query(Events.CONTENT_URI, arrayOf(Events._ID),
            "${Events.CUSTOM_APP_PACKAGE}=? AND ${Events.CUSTOM_APP_URI}=?",
            arrayOf(ctx.packageName, uri), null)?.use { it.moveToFirst() } ?: error("Calendar unavailable")
        if (!exists) {
            val calendar = resolver.query(Calendars.CONTENT_URI, arrayOf(Calendars._ID),
                "${Calendars.VISIBLE}=1 AND ${Calendars.CALENDAR_ACCESS_LEVEL}>=?",
                arrayOf(Calendars.CAL_ACCESS_CONTRIBUTOR.toString()),
                "${Calendars.IS_PRIMARY} DESC, ${Calendars._ID} ASC")?.use {
                if (it.moveToFirst()) it.getLong(0) else null
            } ?: throw NeedsAttention("Add a writable calendar on this phone, then retry from the note.")
            val values = ContentValues().apply {
                put(Events.CALENDAR_ID, calendar)
                put(Events.TITLE, plan.getString("title"))
                put(Events.DTSTART, plan.getLong("start"))
                put(Events.DTEND, plan.getLong("end"))
                val allDay = plan.getBoolean("all_day")
                put(Events.ALL_DAY, if (allDay) 1 else 0)
                put(Events.EVENT_TIMEZONE, if (allDay) "UTC" else plan.getString("zone"))
                if (!plan.isNull("location")) put(Events.EVENT_LOCATION, plan.getString("location"))
                put(Events.CUSTOM_APP_PACKAGE, ctx.packageName)
                put(Events.CUSTOM_APP_URI, uri)
            }
            checkNotNull(resolver.insert(Events.CONTENT_URI, values)) { "Couldn’t save the calendar event." }
        }
        check(ctx.book().edit().putBoolean(key, true).commit())
    }

    fun save(ctx: Context, account: CloudAccount, id: String, plan: JSONObject) {
        write(ctx, account, plan)
        CloudApi.request(account, "/v1/notes/calendar/saved", JSONObject().put("id", id).put("device", device(ctx)))
    }

    fun receipt(plan: JSONObject, saved: Boolean, message: String) = JSONObject()
        .put("id", "calendar-${if (saved) "saved" else "attention"}-${plan.getString("key")}")
        .put("question", plan.getString("title")).put("answer", message)
}
