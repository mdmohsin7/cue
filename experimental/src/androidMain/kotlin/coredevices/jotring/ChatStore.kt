package coredevices.jotring

import android.content.Context
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONObject
import org.json.JSONArray
import java.util.TimeZone

internal fun JSONArray.records() = (0 until length()).map { getJSONObject(it) }

internal object ChatStore {
    private val lock = Mutex()
    private fun key(account: CloudAccount) = "cloud.chat.${account.owner}"
    fun state(ctx: Context, owner: String): JSONObject =
        ctx.book().getString("cloud.chat.$owner", null)?.let(::JSONObject)
            ?: JSONObject().put("turns", JSONArray()).put("items", JSONArray())

    private fun current(ctx: Context, account: CloudAccount) {
        check(CloudAccount.read(ctx)?.scope == account.scope) { "The signed-in account changed." }
    }
    private fun pull(ctx: Context, account: CloudAccount) {
        current(ctx, account)
        val snapshot = CloudApi.request(account, "/v1/chat/state", JSONObject())
        snapshot.getJSONArray("turns")
        store(ctx, account, snapshot)
    }
    private fun store(ctx: Context, account: CloudAccount, snapshot: JSONObject) {
        val items = snapshot.getJSONArray("items").records()
        synchronized(CloudNotebook) {
            current(ctx, account)
            val previous = state(ctx, account.owner).getJSONArray("items").records()
            check(ctx.book().edit().putString(key(account), snapshot.toString()).commit())
            ChatReminders.reconcile(ctx, account.owner, previous, items)
        }
    }
    suspend fun refresh(ctx: Context, account: CloudAccount) = withContext(Dispatchers.IO) {
        lock.withLock { pull(ctx, account) }
    }

    suspend fun history(ctx: Context, account: CloudAccount, before: Long): JSONObject = withContext(Dispatchers.IO) {
        current(ctx, account)
        val page = CloudApi.request(account, "/v1/chat/history", JSONObject().put("before", before))
        current(ctx, account)
        page
    }

    suspend fun send(ctx: Context, account: CloudAccount, question: String, id: String, capture: JSONObject? = null): JSONObject = withContext(Dispatchers.IO) {
        val text = question.trim()
        require(text.length in 1..2000) { "Use between 1 and 2,000 characters." }
        lock.withLock {
            current(ctx, account)
            val body = JSONObject().put("id", id).put("query", text).put("timezone", TimeZone.getDefault().id)
            capture?.let { body.put("capture", it) }
            body.put("calendar_device", CaptureCalendar.device(ctx)).put("calendar_edits", true)
            var reply = try { CloudApi.request(account, "/v1/chat", body) }
            catch (conflict: CloudFailure) {
                if (conflict.status != 409) throw conflict
                current(ctx, account)
                CloudApi.request(account, "/v1/chat", body)
            }
            val event = reply.optJSONObject("calendar_edit") ?: reply.optJSONObject("calendar")
            if (event != null && !event.getBoolean("saved") && event.getString("device") == CaptureCalendar.device(ctx)) {
                try { reply = saveChatCalendar(ctx, account, id, event) }
                catch (e: CaptureCalendar.NeedsAttention) {
                    reply.put("answer", e.message + " Open this message in Chat to finish.")
                }
            }
            reply.getString("answer")
            reply.getJSONArray("sources")
            pull(ctx, account)
            reply
        }
    }

    suspend fun saveReply(ctx: Context, account: CloudAccount, id: String) = withContext(Dispatchers.IO) {
        current(ctx, account)
        CloudApi.request(account, "/v1/chat/save-note", JSONObject().put("id", id))
        current(ctx, account)
        CloudNotebook.sync(ctx, account)
    }

    suspend fun saveChatCalendar(ctx: Context, account: CloudAccount, id: String, event: JSONObject): JSONObject = withContext(Dispatchers.IO) {
        current(ctx, account)
        CaptureCalendar.write(ctx, account, event)
        CloudApi.request(account, "/v1/chat/calendar/saved", JSONObject().put("id", id)
            .put("device", CaptureCalendar.device(ctx)).put("locale", ctx.resources.configuration.locales[0].toLanguageTag()))
    }

    fun listNames(ctx: Context, owner: String): List<String> {
        val snapshot = state(ctx, owner)
        val named = snapshot.optJSONArray("lists") ?: JSONArray()
        return ((0 until named.length()).map(named::getString) + snapshot.getJSONArray("items").records()
            .filter { it.isNull("due_at") }.map { it.getString("list") }).distinct().sorted()
    }

    suspend fun searchItems(ctx: Context, account: CloudAccount, query: String) = withContext(Dispatchers.IO) {
        current(ctx, account)
        val items = CloudApi.request(account, "/v1/items/search", JSONObject().put("query", query)).getJSONArray("items").records()
        current(ctx, account)
        items
    }

    suspend fun manageList(ctx: Context, account: CloudAccount, name: String, action: String, newName: String?) = withContext(Dispatchers.IO) {
        lock.withLock {
            current(ctx, account)
            val change = JSONObject().put("name", name).put("action", action).put("newName", newName)
            CloudApi.request(account, "/v1/lists/manage", change)
            pull(ctx, account)
        }
    }

    suspend fun noteSummary(ctx: Context, account: CloudAccount, id: String, text: String, generate: Boolean) = withContext(Dispatchers.IO) {
        current(ctx, account)
        val request = JSONObject().put("id", id).put("text", text).put("generate", generate)
        val saved = CloudApi.request(account, "/v1/notes/summary", request).optJSONObject("saved")
        current(ctx, account)
        saved
    }

    suspend fun createList(ctx: Context, account: CloudAccount, id: String, name: String, titles: List<String>) = withContext(Dispatchers.IO) {
        lock.withLock {
            current(ctx, account)
            CloudApi.request(account, "/v1/lists/create", JSONObject().put("id", id).put("name", name).put("titles", JSONArray(titles)))
            pull(ctx, account)
        }
    }

    suspend fun changeItem(ctx: Context, account: CloudAccount, original: JSONObject, update: JSONObject?) = withContext(Dispatchers.IO) {
        lock.withLock {
            current(ctx, account)
            val body = JSONObject().put("id", original.getString("id")).put("previousTitle", original.getString("title"))
                .put("previousList", original.getString("list")).put("change", update ?: JSONObject.NULL)
            CloudApi.request(account, "/v1/items/change", body)
            pull(ctx, account)
        }
    }

    suspend fun createItem(ctx: Context, account: CloudAccount, id: String, title: String, list: String, due: Long?, sourceNote: String? = null) = withContext(Dispatchers.IO) {
        val body = JSONObject().put("id", id).put("title", title.trim()).put("list", list.trim()).put("due_at", due ?: JSONObject.NULL)
        sourceNote?.let { body.put("sourceNote", it) }
        lock.withLock {
            current(ctx, account)
            CloudApi.request(account, "/v1/items/create", body).getJSONObject("item")
            pull(ctx, account)
        }
    }

    suspend fun respondToReminder(ctx: Context, account: CloudAccount, body: JSONObject) = withContext(Dispatchers.IO) {
        lock.withLock {
            current(ctx, account)
            CloudApi.request(account, "/v1/reminders/respond", body)
            pull(ctx, account)
        }
    }

    suspend fun editReminder(ctx: Context, account: CloudAccount, original: JSONObject, title: String, due: Long) = withContext(Dispatchers.IO) {
        val change = JSONObject().put("id", original.getString("id")).put("title", title.trim()).put("due_at", due)
            .put("previousTitle", original.getString("title")).put("previousDue", original.getLong("due_at"))
        lock.withLock {
            current(ctx, account)
            val updated = try { CloudApi.request(account, "/v1/reminders/edit", change).getJSONObject("item") }
            catch (failure: CloudFailure) {
                if (failure.status == 409) pull(ctx, account)
                throw failure
            }
            val snapshot = state(ctx, account.owner)
            val rows = snapshot.getJSONArray("items")
            val index = rows.records().indexOfFirst { it.getString("id") == updated.getString("id") }
            if (index < 0) rows.put(updated) else rows.put(index, updated)
            store(ctx, account, snapshot)
        }
    }

    suspend fun setDone(ctx: Context, account: CloudAccount, id: String, done: Boolean) = withContext(Dispatchers.IO) {
        lock.withLock {
            current(ctx, account)
            CloudApi.request(account, "/v1/chat/item", JSONObject().put("id", id).put("done", done))
            pull(ctx, account)
        }
    }

    suspend fun updateLinkedReminder(ctx: Context, account: CloudAccount, id: String, title: String, due: Long, item: String?) = withContext(Dispatchers.IO) {
        lock.withLock {
            current(ctx, account)
            CloudApi.request(account, "/v1/notes/reminder", JSONObject().put("id", id).put("title", title).put("due", due).put("item", item))
            pull(ctx, account)
        }
    }

    suspend fun noteActions(ctx: Context, account: CloudAccount, id: String, retry: Boolean = false, receipt: Boolean = false, answer: String? = null, questionId: String? = null): JSONObject = withContext(Dispatchers.IO) {
        current(ctx, account)
        val body = JSONObject().put("id", id).put("receipt", receipt)
        if (retry) {
            CloudApi.request(account, "/v1/notes/actions/retry", JSONObject().put("id", id).put("answer", answer).put("question_id", questionId))
            CaptureConfirmation.track(ctx, account, id, newAttempt = true)
        }
        current(ctx, account)
        val result = CloudApi.request(account, "/v1/notes/actions", body)
        current(ctx, account)
        check(result.getString("state") in setOf("none", "pending", "failed", "done"))
        result.getJSONArray("items")
        result
    }

    suspend fun summary(ctx: Context, account: CloudAccount, text: String) = withContext(Dispatchers.IO) {
        current(ctx, account)
        require(text.trim().length in 1..32768) { "Choose a note with 1 to 32,768 characters to summarize." }
        val response = CloudApi.request(account, "/v1/summary", JSONObject().put("text", text))
        current(ctx, account)
        response.getString("summary")
    }
}
