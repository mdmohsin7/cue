package coredevices.jotring

import android.content.Context
import android.util.Base64
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import java.net.URL
import java.security.MessageDigest
import java.util.UUID

internal data class CloudAccount(val server: String, val email: String, val userId: String, val scope: String, val token: String) {
    val owner: String = Base64.encodeToString(MessageDigest.getInstance("SHA-256")
        .digest("$server\u0000$userId".toByteArray()), Base64.NO_WRAP or Base64.URL_SAFE)
    fun encoded() = JSONObject().put("server", server).put("email", email).put("id", userId)
        .put("scope", scope).put("token", token).toString()

    companion object {
        fun read(ctx: Context): CloudAccount? {
            val raw = Secrets.read(ctx, "cloud-session") ?: return null
            val obj = JSONObject(raw)
            return CloudAccount(obj.getString("server"), obj.getString("email"), obj.getString("id"),
                obj.getString("scope"), obj.getString("token")).takeIf { CloudNotebook.active(ctx) == it.owner }
        }
    }
}

internal class CloudFailure(val status: Int, message: String) : IOException(message)

internal object CloudApi {
    fun origin(address: String): String {
        val u = runCatching { URI(address.trim()) }.getOrNull()
        val host = u?.host?.lowercase()
        require(u != null && !host.isNullOrBlank() && u.rawUserInfo == null && u.rawQuery == null &&
            u.rawFragment == null && (u.port == -1 || u.port in 1..65535) && u.path.orEmpty() in listOf("", "/") &&
            (u.scheme.equals("https", true) || (u.scheme == "http" && host in listOf("localhost", "127.0.0.1", "[::1]", "10.0.2.2")))) {
            "Enter an HTTPS server origin. Local development also supports localhost or 10.0.2.2 over HTTP."
        }
        val normalizedPort = u.port.takeUnless { it == 443 && u.scheme.equals("https", true) || it == 80 && u.scheme == "http" } ?: -1
        return URI(u.scheme.lowercase(), null, host, normalizedPort, null, null, null).toASCIIString()
    }

    fun windowImage(account: CloudAccount, id: String, thumbnail: Boolean = false): android.graphics.Bitmap {
        val conn = URL(account.server + "/v1/screenshot?id=" + android.net.Uri.encode(id)).openConnection() as HttpURLConnection
        try {
            conn.instanceFollowRedirects = false
            conn.useCaches = false
            conn.connectTimeout = 10000
            conn.readTimeout = 20000
            conn.setRequestProperty("Authorization", "Bearer " + account.token)
            val limit = 3 * 1024 * 1024
            if (conn.responseCode != 200 || conn.contentType != "image/jpeg" || conn.contentLength > limit)
                throw IOException("Screenshot unavailable")
            val bytes = java.io.ByteArrayOutputStream()
            conn.inputStream.use { input ->
                val buffer = ByteArray(16384)
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    if (bytes.size() + count > limit) throw IOException("Screenshot too large")
                    bytes.write(buffer, 0, count)
                }
            }
            val data = bytes.toByteArray()
            val options = android.graphics.BitmapFactory.Options().apply { inJustDecodeBounds = true }
            android.graphics.BitmapFactory.decodeByteArray(data, 0, data.size, options)
            if (options.outWidth !in 1..4096 || options.outHeight !in 1..4096) throw IOException("Invalid screenshot")
            options.inJustDecodeBounds = false
            if (thumbnail) {
                var sample = 1
                while (maxOf(options.outWidth, options.outHeight) / sample > 256) sample *= 2
                options.inSampleSize = sample
            }
            return android.graphics.BitmapFactory.decodeByteArray(data, 0, data.size, options) ?: throw IOException("Unreadable screenshot")
        } finally { conn.disconnect() }
    }

    private data class Response(val json: JSONObject, val token: String?)
    private fun post(server: String, path: String, body: JSONObject, token: String?): Response {
        val conn = URL(server + path).openConnection() as HttpURLConnection
        try {
            conn.requestMethod = "POST"
            conn.instanceFollowRedirects = false
            conn.connectTimeout = 10_000
            conn.readTimeout = if (path == "/v1/chat" || path == "/v1/recall") 90_000 else 60_000
            conn.setRequestProperty("Content-Type", "application/json")
            conn.setRequestProperty("Accept", "application/json")
            if (path.startsWith("/api/auth/")) conn.setRequestProperty("Origin", server)
            if (token != null) conn.setRequestProperty("Authorization", "Bearer $token")
            conn.doOutput = true
            conn.outputStream.use { it.write(body.toString().toByteArray()) }
            val status = conn.responseCode
            if (status !in 200..299) {
                val detail = when (status) {
                    401, 403 -> if (token == null) "Sign-in was declined. Try signing in again." else "Your session has expired. Sign in again."
                    409 -> if (path == "/v1/chat") "The conversation changed on another device. Try sending again." else "The server couldn’t accept this change."
                    422 -> "The server couldn’t accept these details. Check the information and try again."
                    503 -> if (path == "/v1/chat" || path == "/v1/summary") "The server’s chat model is unavailable. Try again shortly." else "The server is temporarily unavailable."
                    429 -> "Too many requests. Please try again shortly."
                    else -> "The server returned HTTP $status."
                }
                throw CloudFailure(status, detail)
            }
            val content = conn.inputStream.bufferedReader().use { it.readText() }
            return Response(if (content.isBlank()) JSONObject() else JSONObject(content), conn.getHeaderField("set-auth-token"))
        } finally { conn.disconnect() }
    }

    suspend fun completeGoogle(ctx: Context, server: String, code: String, verifier: String) = withContext(Dispatchers.IO) {
        val result = post(server, "/v1/login/exchange", JSONObject().put("code", code).put("verifier", verifier), null)
        finishLogin(ctx, server, result)
    }

    private fun finishLogin(ctx: Context, server: String, result: Response) {
        val token = result.token?.takeIf { it.isNotBlank() } ?: error("The server did not issue a native session. Check the server’s bearer authentication configuration.")
        val user = result.json.getJSONObject("user")
        val account = CloudAccount(server, user.getString("email"), user.getString("id"), UUID.randomUUID().toString(), token)
        CloudNotebook.activate(ctx, account)
    }

    suspend fun signOut(ctx: Context) = withContext(Dispatchers.IO) {
        val account = CloudAccount.read(ctx) ?: return@withContext
        CloudNotebook.deactivate(ctx)
        jotringAgent.setAskGesture(null)
        try { post(account.server, "/api/auth/sign-out", JSONObject(), account.token) }
        catch (_: IOException) { throw IOException("Signed out on this phone. The server couldn’t confirm session revocation.") }
        Unit
    }

    fun request(account: CloudAccount, path: String, body: JSONObject) =
        post(account.server, path, body, account.token).json
}
