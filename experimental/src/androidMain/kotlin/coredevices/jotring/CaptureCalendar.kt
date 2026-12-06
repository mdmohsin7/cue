package coredevices.jotring

import android.Manifest
import android.content.ContentValues
import android.content.Context
import android.content.pm.PackageManager
import android.provider.CalendarContract.Calendars
import android.provider.CalendarContract.Events
import androidx.core.content.ContextCompat
import android.text.format.DateFormat
import android.text.format.DateUtils
import java.util.Formatter
import java.util.TimeZone
import java.util.UUID
import coredevices.ring.R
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

    fun displayDate(ctx: Context, plan: JSONObject): String {
        val allDay = plan.getBoolean("all_day")
        val start = plan.getLong("start")
        val zone = TimeZone.getTimeZone(if (allDay) "UTC" else plan.getString("zone"))
        val dateFlags = DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_SHOW_WEEKDAY or
            DateUtils.FORMAT_ABBREV_ALL or DateUtils.FORMAT_SHOW_YEAR
        val clock = if (DateFormat.is24HourFormat(ctx)) DateUtils.FORMAT_24HOUR else DateUtils.FORMAT_12HOUR
        val flags = if (allDay) dateFlags else dateFlags or DateUtils.FORMAT_SHOW_TIME or clock
        val locale = ctx.resources.configuration.locales[0]
        val date = DateUtils.formatDateRange(ctx, Formatter(locale), start, start, flags, zone.id).toString()
        return when {
            allDay -> "$date · ${ctx.getString(R.string.calendar_all_day)}"
            zone.getOffset(start) != TimeZone.getDefault().getOffset(start) ->
                "$date ${zone.getDisplayName(zone.inDaylightTime(java.util.Date(start)), TimeZone.SHORT, locale)}"
            else -> date
        }
    }

    fun savedReceipt(ctx: Context, plan: JSONObject) =
        receipt(plan, true, "Added to Calendar · ${plan.getString("title")} · ${displayDate(ctx, plan)}")

    class NeedsAttention(message: String) : Exception(message)

    @Synchronized fun write(ctx: Context, account: CloudAccount, plan: JSONObject) {
        check(CloudAccount.read(ctx)?.scope == account.scope && plan.getString("device") == device(ctx))
        val key = "calendar.saved.${account.owner}.${plan.getString("key")}"
        if (ctx.book().getBoolean(key, false)) return
        if (!allowed(ctx)) throw NeedsAttention("Calendar access is off.")
        val resolver = ctx.contentResolver
        if (plan.has("originalKey")) {
            val reference = "cue://calendar/${plan.getString("originalKey")}"
            val filter = "${Events.CUSTOM_APP_PACKAGE}=? AND ${Events.CUSTOM_APP_URI}=? AND ${Events.DELETED}=0"
            val args = arrayOf(ctx.packageName, reference)
            val start = plan.getLong("start")
            val end = plan.getLong("end")
            val previous = plan.getLong("previousStart")
            val previousEnd = plan.getLong("previousEnd")
            val values = ContentValues().apply { put(Events.DTSTART, start); put(Events.DTEND, end) }
            val row = resolver.query(Events.CONTENT_URI, arrayOf(Events._ID, Events.DTSTART, Events.DTEND, Events.TITLE, Events.RRULE),
                filter, args, null)?.use {
                if (!it.moveToFirst() || it.count != 1 || it.getString(3) != plan.getString("title") || !it.getString(4).isNullOrEmpty()) null
                else Triple(it.getLong(0), it.getLong(1), it.getLong(2))
            } ?: throw NeedsAttention("Couldn't find the original event. Check it in Calendar.")
            if (row.second != start || row.third != end) {
                val changed = resolver.update(Events.CONTENT_URI, values,
                    "$filter AND ${Events._ID}=? AND ${Events.DTSTART}=? AND ${Events.DTEND}=?",
                    args + arrayOf(row.first.toString(), previous.toString(), previousEnd.toString()))
                if (changed != 1) throw NeedsAttention("The event changed in Calendar. Open Calendar to adjust it.")
            }
            check(ctx.book().edit().putBoolean(key, true).commit())
            return
        }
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
            } ?: throw NeedsAttention("Add a writable calendar on this phone, then try again.")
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
