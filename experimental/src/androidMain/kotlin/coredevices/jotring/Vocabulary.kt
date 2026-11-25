package coredevices.jotring

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject

internal data class Spelling(val heard: String, val spelling: String, val updated: Long = 0) {
    fun json() = JSONObject().put("heard", heard).put("spelling", spelling).put("updated", updated)

    companion object {
        private val word = Regex("""[\p{L}\p{M}\p{N}_]+(?:['’\-][\p{L}\p{M}\p{N}_]+)*""")

        fun suggestion(before: String, after: String): Spelling? {
            val old = word.findAll(before).toList()
            val new = word.findAll(after).toList()
            var start = 0
            while (start < minOf(old.size, new.size) && old[start].value == new[start].value) start++
            var a = old.size
            var b = new.size
            while (a > start && b > start && old[a - 1].value == new[b - 1].value) { a--; b-- }
            if (a - start !in 1..3 || b - start !in 1..3) return null
            val from = old.subList(start, a).joinToString(" ") { it.value }
            val to = new.subList(start, b).joinToString(" ") { it.value }
            val range = old[start].range.first..old[a - 1].range.last
            if (from.lowercase().length > 80 || to.length > 80 || before.substring(range) != from ||
                before.replaceRange(range, to) != after) return null
            return Spelling(from.lowercase(), to)
        }

        fun apply(rules: List<Spelling>, text: String): String {
            val values = rules.filter { it.spelling.isNotEmpty() }.associateBy { it.heard }
            if (values.isEmpty()) return text
            val options = values.keys.sortedByDescending { it.length }.joinToString("|") { phrase ->
                phrase.split(" ").joinToString("[ \\t]+") { Regex.escape(it) }
            }
            val edge = """[\p{L}\p{M}\p{N}_'’\-]"""
            return Regex("(?<!$edge)(?:$options)(?!$edge)", RegexOption.IGNORE_CASE).replace(text) { match ->
                values[match.value.lowercase().replace(Regex("[ \\t]+"), " ")]?.spelling ?: match.value
            }
        }
    }
}

internal object Vocabulary {
    fun scope(ctx: Context) = CloudNotebook.active(ctx).takeIf { CloudNotebook.enabled(ctx) }
    private fun key(owner: String?) = "vocabulary." + (owner ?: "local")
    private fun decode(array: JSONArray) = List(array.length()) { i ->
        val row = array.getJSONObject(i)
        Spelling(row.getString("heard"), row.getString("spelling"), row.getLong("updated"))
    }
    private fun encode(rules: Collection<Spelling>) = JSONArray().apply { rules.forEach { put(it.json()) } }
    fun rules(ctx: Context, owner: String?) = decode(JSONArray(ctx.book().getString(key(owner), "[]")))
    @Synchronized fun adoptGuestRules(ctx: Context, owner: String) {
        val guest = rules(ctx, null)
        if (guest.isEmpty()) return
        merge(ctx, owner, guest)
        ctx.book().edit().remove(key(null)).apply()
    }
    @Synchronized fun remember(ctx: Context, owner: String?, rule: Spelling) {
        val previous = rules(ctx, owner).find { it.heard == rule.heard }?.updated ?: 0
        merge(ctx, owner, listOf(rule.copy(updated = maxOf(System.currentTimeMillis(), previous + 1))))
        if (owner != null) CloudNotebook.schedule(ctx)
    }
    @Synchronized private fun merge(ctx: Context, owner: String?, changes: List<Spelling>) {
        val entries = rules(ctx, owner).associateBy { it.heard }.toMutableMap()
        for (item in changes) {
            val old = entries[item.heard]
            if (old == null || old.updated < item.updated || old.updated == item.updated && old.spelling < item.spelling)
                entries[item.heard] = item
        }
        ctx.book().edit().putString(key(owner), encode(entries.values).toString()).apply()
    }
    fun sync(ctx: Context, account: CloudAccount) {
        val body = JSONObject().put("rules", encode(rules(ctx, account.owner)))
        val reply = CloudApi.request(account, "/v1/vocabulary", body)
        merge(ctx, account.owner, decode(reply.getJSONArray("rules")))
    }
}
