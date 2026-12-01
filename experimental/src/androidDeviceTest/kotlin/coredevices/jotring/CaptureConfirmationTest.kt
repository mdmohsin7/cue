package coredevices.jotring

import androidx.test.platform.app.InstrumentationRegistry
import androidx.work.WorkManager
import java.net.InetAddress
import java.net.ServerSocket
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread
import kotlin.test.*

class CaptureConfirmationTest {
    @Test fun interruptedWorkerRecoversPendingCaptureAndConsumesReceiptOnce() {
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        val nonce = UUID.randomUUID().toString()
        val firstPoll = CountDownLatch(1)
        val ready = AtomicBoolean(false)
        ServerSocket(0, 8, InetAddress.getByName("127.0.0.1")).use { server ->
            val account = CloudAccount("http://127.0.0.1:${server.localPort}", "", nonce, nonce, "fixture")
            val pending = "capture.pending.${account.owner}.note"
            val received = "capture.received.${account.owner}.result"
            val worker = thread(isDaemon = true) {
                while (!server.isClosed) {
                    val socket = try { server.accept() } catch (_: java.net.SocketException) { break }
                    socket.use {
                        val input = it.getInputStream().bufferedReader()
                        val path = input.readLine()?.split(" ")?.getOrNull(1)
                        while (!input.readLine().isNullOrEmpty()) { }
                        val response = when {
                            path == "/v1/chat/state" -> """{"turns":[],"items":[]}"""
                            ready.get() -> """{"state":"done","items":[],"receipt":{"id":"result","answer":"Created two items"}}"""
                            else -> """{"state":"failed","retry_scheduled":true,"items":[]}"""
                        }
                        it.getOutputStream().write(("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" +
                            "Content-Length: ${response.length}\r\nConnection: close\r\n\r\n" + response).toByteArray())
                        if (path == "/v1/notes/actions") firstPoll.countDown()
                    }
                }
            }
            val prefs = ctx.book()
            // This is a test APK with a separate sandbox.
            Secrets.save(ctx, "cloud-session", account.encoded())
            assertTrue(prefs.edit().putString("cloud.active", account.owner).commit())
            try {
                CaptureConfirmation.track(ctx, account, "note")
                assertTrue(firstPoll.await(35, TimeUnit.SECONDS), "worker requested the note result")
                val attempt = assertNotNull(prefs.getString(pending, null))
                WorkManager.getInstance(ctx).cancelUniqueWork("capture.confirm.$attempt").result.get()
                assertEquals(attempt, prefs.getString(pending, null))
                ready.set(true)
                CaptureConfirmation.resume(ctx, account)
                val deadline = android.os.SystemClock.elapsedRealtime() + 35_000
                while (prefs.contains(pending) && android.os.SystemClock.elapsedRealtime() < deadline) Thread.sleep(100)
                assertFalse(prefs.contains(pending))
                assertTrue(prefs.getBoolean(received, false))
                // A replay with the same ID must be ignored before attempting to read or present its answer.
                CaptureConfirmation.deliver(ctx, account, org.json.JSONObject().put("id", "result"))
            } finally {
                prefs.edit().remove("cloud.active").remove(pending).remove(received).apply()
                ctx.getSharedPreferences("jotring.credentials", 0).edit().remove("cloud-session").apply()
                server.close()
                worker.join(1000)
            }
        }
    }
}
