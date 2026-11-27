package coredevices.jotring

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.util.Base64
import java.security.MessageDigest
import java.security.SecureRandom
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeoutOrNull

internal object GoogleLogin {
    private data class Request(val state: String, val result: CompletableDeferred<Uri>)
    private var active: Request? = null
    private fun encode(bytes: ByteArray): String =
        Base64.encodeToString(bytes, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
    private fun random(): String = encode(ByteArray(32).also { SecureRandom().nextBytes(it) })

    // The browser returns only a short-lived code. The verifier never leaves this app
    // until it exchanges the code over HTTPS with the server that started the request.
    suspend fun signIn(ctx: Context, address: String) {
        val server = CloudApi.origin(address)
        val verifier = random()
        val request = Request(random(), CompletableDeferred())
        check(active == null) { "A Google sign-in is already open." }
        active = request
        try {
            val challenge = encode(MessageDigest.getInstance("SHA-256").digest(verifier.toByteArray(Charsets.US_ASCII)))
            val url = Uri.parse("$server/v1/login/google").buildUpon()
                .appendQueryParameter("state", request.state).appendQueryParameter("challenge", challenge).build()
            ctx.startActivity(Intent(Intent.ACTION_VIEW, url).addCategory(Intent.CATEGORY_BROWSABLE))
            val callback = withTimeoutOrNull(600_000) { request.result.await() }
                ?: error("Google sign-in expired. Try again.")
            if (callback.getQueryParameter("error") == "unavailable") error("Google sign-in hasn’t been configured on this server.")
            val code = callback.getQueryParameter("code")
            require(code != null && code.matches(Regex("[A-Za-z0-9_-]{43}"))) { "Google sign-in was declined or cancelled." }
            CloudApi.completeGoogle(ctx, server, code, verifier)
        } finally {
            if (active === request) active = null
        }
    }

    // A valid callback completes the deferred before it brings the app to the foreground.
    // Returning with Android Back instead leaves it pending and should immediately allow a retry.
    fun browserReturned() { active?.result?.cancel() }

    fun complete(uri: Uri?): Boolean {
        val request = active ?: return false
        if (uri?.scheme != "jotringauth" || uri.host != "login" || uri.path != "/complete" ||
            uri.getQueryParameter("state") != request.state) return false
        return request.result.complete(uri)
    }
}

class GoogleLoginCallback : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (GoogleLogin.complete(intent.data)) {
            packageManager.getLaunchIntentForPackage(packageName)?.let {
                it.addFlags(Intent.FLAG_ACTIVITY_REORDER_TO_FRONT or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                startActivity(it)
            }
        }
        finish()
    }
}
