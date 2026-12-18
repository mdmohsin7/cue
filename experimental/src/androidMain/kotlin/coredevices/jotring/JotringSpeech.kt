package coredevices.jotring

import android.content.Context
import coredevices.ring.service.recordings.NOTEBOOK_SPEECH_CACHE
import coredevices.ring.service.recordings.notebookSpeechWav
import kotlinx.io.files.Path
import androidx.work.*
import java.io.File
import kotlinx.coroutines.*

internal fun recordings(ctx: Context) = File(ctx.noBackupFilesDir, "JotringAudio")
internal fun recordingFile(ctx: Context, id: String) = File(recordings(ctx), "$id.wav")

internal suspend fun speechFile(ctx: Context, id: String): File {
    val wav = notebookSpeechWav(Path(recordingFile(ctx, id).absolutePath), Path(ctx.cacheDir.absolutePath))
    return File(wav.toString())
}

class JotringSpeech(ctx: Context, params: WorkerParameters) : CoroutineWorker(ctx, params) {
    companion object {
        private val recovery = CoroutineScope(SupervisorJob() + Dispatchers.IO)

        // Register the entry, attachment and pending job together, including on upgrade.
        private fun register(ctx: Context, id: String, pressed: Long) {
            val prefs = ctx.book()
            if (prefs.contains("clip.$id") && (!prefs.contains("audio.$id") || prefs.contains("speech.routed.$id"))) return
            val route = if (prefs.contains("agent.$id") || prefs.getString("speech.hostedRoute.$id", null) == "notebook")
                MacLink.CaptureRoute("notebook") else MacLink.resolveCapture(ctx, pressed)
            register(ctx, id, pressed, route)
        }

        private fun register(ctx: Context, id: String, pressed: Long, route: MacLink.CaptureRoute): Unit = synchronized(CloudNotebook) {
            val prefs = ctx.book()
            val file = recordingFile(ctx, id)
            if (prefs.getBoolean("removed.$id", false)) {
                file.delete()
                return
            }
            if (prefs.contains("clip.$id") && (!prefs.contains("audio.$id") || prefs.contains("speech.routed.$id"))) return
            if (!file.isFile) return
            val entry = Entry.load(ctx, id)
            val time = pressed.takeIf { it > 0 } ?: file.lastModified()
            val edit = prefs.edit()
            val target = route.target.takeUnless { it == "notebook" }
            // A transcript from an older build may already be synced as a note.
            val classified = if (entry == null || entry.text.isBlank()) (entry ?: Entry(id = id, time = time)).copy(dictationTarget = target) else entry
            edit.putString("note.$id", classified.json()).putBoolean("speech.routed.$id", true)
                .putString("speech.field.$id", route.field).putString("speech.peer.$id", route.peer)
            if (route.page) edit.putBoolean("speech.page.$id", true)
            route.gesture?.let { edit.putLong("speech.gesture.$id", it) }
            if (prefs.contains("clip.$id")) {
                check(edit.commit())
                return
            }
            CloudNotebook.bindQuestion(ctx, edit, id)
            val owner = prefs.getString("cloud.owner.$id", null) ?: Vocabulary.scope(ctx)
            if (owner != null && prefs.getString("agent.$id", null)?.startsWith("ask:") != true) edit.putString("cloud.owner.$id", owner)
            edit.putString("speech.vocabulary.$id", owner ?: "")
            val ready = entry?.text?.isNotBlank() == true
            edit.putString("clip.$id", if (ready) "ready" else "pending")
            if (!ready) edit.putLong("audio.$id", pressed)
            check(edit.commit())
            Unit
        }

        fun retryNotebook(ctx: Context, id: String) = synchronized(CloudNotebook) {
            val prefs = ctx.book()
            val entry = Entry.load(ctx, id) ?: return@synchronized
            if (entry.text.isNotBlank() || entry.dictationTarget != null || !recordingFile(ctx, id).isFile ||
                prefs.getString("clip.$id", null) !in setOf("failed", "silent")) return@synchronized
            val owner = prefs.getString("cloud.owner.$id", null)
            if (owner != null && owner != CloudAccount.read(ctx)?.owner) return@synchronized
            check(prefs.edit().putLong("audio.$id", entry.time).putString("clip.$id", "pending")
                .putBoolean("speech.routed.$id", true).commit())
            schedule(ctx, id, replace = true)
        }

        fun retryPageComments(ctx: Context) {
            val prefs = ctx.book()
            for (key in prefs.all.keys.filter { it.startsWith("speech.waitingPage.") }) {
                val id = key.removePrefix("speech.waitingPage.")
                if (prefs.contains("audio.$id")) schedule(ctx, id, replace = true)
            }
        }

        fun enqueue(ctx: Context, id: String, pressed: Long) {
            register(ctx, id, pressed)
            if (ctx.book().contains("audio.$id")) schedule(ctx, id)
        }

        fun resume(ctx: Context, providerChanged: Boolean = false) {
            recovery.launch {
                val prefs = ctx.book()
                val migrating = prefs.getString("speech.provider", null) in setOf("deepgram", "assemblyai")
                if (migrating) prefs.edit().putString("speech.provider", SpeechProvider.OnDevice.key).remove("speech.issue").apply()
                recordings(ctx).listFiles()?.filter { it.extension == "wav" }?.forEach { file ->
                    val id = file.nameWithoutExtension
                    register(ctx, id, prefs.getLong("audio.$id", 0))
                }
                prefs.all.keys.filter { it.startsWith("audio.") }.forEach { schedule(ctx, it.removePrefix("audio."), providerChanged || migrating) }
            }
        }

        @Synchronized internal fun delete(ctx: Context, id: String) {
            synchronized(CloudNotebook) {
                val prefs = ctx.book()
                val existing = Entry.load(ctx, id)
                val edit = prefs.edit().remove("note.$id").remove("audio.$id").remove("clip.$id").remove("agent.$id").remove("speech.vocabulary.$id").remove("speech.waitingPage.$id").remove("speech.page.$id").remove("speech.gesture.$id").remove("speech.field.$id").remove("speech.peer.$id").remove("speech.routed.$id")
                if (existing != null) CloudNotebook.mark(ctx, edit, existing, deleted = true)
                if (prefs.contains("clip.$id")) edit.putBoolean("removed.$id", true)
                check(edit.commit())
                removeLocalAudio(ctx, id)
            }
            CloudNotebook.schedule(ctx)
        }

        internal fun removeLocalAudio(ctx: Context, id: String) {
            val file = recordingFile(ctx, id)
            file.delete()
            File(File(ctx.cacheDir, "JotringTranscriptionV1"), file.name).delete()
            File(File(ctx.cacheDir, "JotringSpeechV2"), file.name).delete()
            File(File(ctx.cacheDir, NOTEBOOK_SPEECH_CACHE), file.name).delete()
            File(File(ctx.cacheDir, "JotringSpeechV1"), file.name).delete()
            WorkManager.getInstance(ctx).cancelUniqueWork("jotring.upload.$id")
        }

        private fun schedule(ctx: Context, id: String, replace: Boolean = false) {
            val builder = OneTimeWorkRequestBuilder<JotringSpeech>().setInputData(workDataOf("id" to id))
            if (SpeechProvider.selected(ctx) != SpeechProvider.OnDevice) {
                builder.setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
            }
            WorkManager.getInstance(ctx).enqueueUniqueWork("jotring.upload.$id", if (replace) ExistingWorkPolicy.REPLACE else ExistingWorkPolicy.KEEP, builder.build())
        }

        @Synchronized private fun transcribed(ctx: Context, id: String, words: String): Entry? = synchronized(CloudNotebook) {
            val current = Entry.load(ctx, id) ?: return null
            val edit = ctx.book().edit()
            edit.putBoolean("speech.analyze.$id", SpeechProvider.selected(ctx) != SpeechProvider.OnDevice || ctx.book().getBoolean("speech.analyzeLocalCaptures", false))
            if (words.isBlank()) {
                check(edit.putString("clip.$id", "silent").remove("audio.$id").commit())
                return null
            }
            val entry = current.copy(text = current.text.ifBlank { words })
            CloudNotebook.mark(ctx, edit, entry)
            check(edit.putString("note.$id", entry.json()).putString("clip.$id", "ready").commit())
            CloudNotebook.schedule(ctx)
            entry.copy(text = words)
        }

        @Synchronized private fun issue(ctx: Context, id: String, message: String) {
            if (ctx.book().contains("audio.$id")) ctx.book().edit().putString("clip.$id", "failed").putString("speech.issue", message).apply()
        }
    }

    override suspend fun doWork(): Result = withContext(Dispatchers.IO) {
        val ctx = applicationContext
        val id = inputData.getString("id") ?: return@withContext Result.failure()
        val prefs = ctx.book()
        if (!prefs.contains("audio.$id")) return@withContext Result.success()
        val pressed = prefs.getLong("audio.$id", 0)
        register(ctx, id, pressed)
        var entry = Entry.load(ctx, id) ?: return@withContext Result.failure()
        if (prefs.getString("clip.$id", null) != "ready") {
            val provider = SpeechProvider.selected(ctx)
            if (!provider.configured(ctx)) return@withContext Result.success()
            if (!recordingFile(ctx, id).isFile) {
                jotringAgent.report("transcription_failed", id)
                return@withContext Result.failure()
            }
            val file = try {
                speechFile(ctx, id)
            } catch (cancel: CancellationException) { throw cancel }
            catch (_: Exception) {
                issue(ctx, id, "Couldn’t prepare this recording for transcription.")
                jotringAgent.report("transcription_failed", id)
                return@withContext Result.retry()
            }
            CaptureState.transcribing(id, true, pressed)
            jotringAgent.report("transcribing", id)
            var outcome = "transcription_failed"
            try {
                if (SpeechProvider.selected(ctx) != provider) {
                    outcome = "cancelled"
                    return@withContext Result.retry()
                }
                val owner = prefs.getString("cloud.owner.$id", null)
                    ?: prefs.getString("speech.vocabulary.$id", "")?.takeIf { it.isNotEmpty() }
                val words = if (provider == SpeechProvider.Hosted) {
                    val routeKey = "speech.hostedRoute.$id"
                    val notebook = prefs.getString(routeKey, null)?.let { it == "notebook" } ?: (
                        prefs.getString("agent.$id", null) == null && prefs.getLong("cloud.signedAt", Long.MAX_VALUE) <= pressed && entry.dictationTarget == null
                    ).also { check(prefs.edit().putString(routeKey, if (it) "notebook" else "text").commit()) }
                    val deferAnalysis = notebook && spokenAgents.activeAt(pressed, owner.orEmpty())
                    if (deferAnalysis) check(prefs.edit().putString(routeKey, "classify").commit())
                    val remote = if (notebook && !deferAnalysis) CloudNotebook.hostedRecordingId(ctx, id, owner) else null
                    val response = provider.hosted(ctx, file, owner, remote, pressed)
                    CloudAccount.read(ctx)?.takeIf { it.owner == owner }?.let { account ->
                        if (remote != null && response.optBoolean("analysis_queued"))
                            CaptureConfirmation.track(ctx, account, remote)
                        response.optJSONObject("receipt")?.let { CaptureConfirmation.deliver(ctx, account, it) }
                    }
                    response.getString("text")
                } else provider.transcribe(ctx, file, owner)
                ensureActive()
                if (SpeechProvider.selected(ctx) != provider) {
                    outcome = "cancelled"
                    return@withContext Result.retry()
                }
                val result = transcribed(ctx, id, words)
                outcome = when {
                    words.isBlank() -> "no_speech"
                    result == null -> "cancelled"
                    else -> "transcribed"
                }
                entry = result ?: return@withContext Result.success()
            } catch (cancel: CancellationException) {
                outcome = "cancelled"
                throw cancel
            } catch (failure: SpeechProvider.HttpFailure) {
                issue(ctx, id, failure.message.orEmpty())
                return@withContext if (failure.code == 429 || failure.code >= 500) Result.retry() else Result.failure()
            } catch (_: kotlinx.serialization.SerializationException) {
                issue(ctx, id, "${provider.label} returned an unreadable response.")
                return@withContext Result.retry()
            } catch (_: java.io.IOException) {
                issue(ctx, id, "Couldn’t finish transcription. Your recording is saved.")
                return@withContext Result.retry()
            } finally {
                jotringAgent.report(outcome, id)
                CaptureState.transcribing(id, false)
            }
        }
        if (!prefs.contains("audio.$id")) return@withContext Result.success()
        val target = prefs.getString("agent.$id", null)
        val owned = prefs.getString("cloud.owner.$id", null) == CloudNotebook.active(ctx)
        val named = if (owned && entry.dictationTarget == null && (target == null || target.startsWith("ask:")) &&
            prefs.getString("speech.hostedRoute.$id", null) != "notebook") spokenAgents.target(entry.text, pressed, CloudNotebook.active(ctx).orEmpty()) else null
        if (named != null) {
            val result = spokenAgents.deliver(id, named, entry.text, pressed, prefs.getString("cloud.owner.$id", null).orEmpty())
            if (prefs.getString("cloud.owner.$id", null) == CloudNotebook.active(ctx)) {
                Recall.notifyReply(ctx, result, id)
                CloudAccount.read(ctx)?.let { account ->
                    try { PrivateReplyAudio.read(ctx, account, result) }
                    catch (cancel: CancellationException) { throw cancel }
                    catch (_: Exception) { /* The response is still in the note. */ }
                }
            }
        } else if (target == null && prefs.getString("speech.hostedRoute.$id", null) != "notebook") {
            when (MacLink.route(ctx, entry, pressed)) {
                MacLink.Destination.Retry -> {
                    if (prefs.getBoolean("speech.page.$id", false)) prefs.edit().putBoolean("speech.waitingPage.$id", true).apply()
                    return@withContext Result.retry()
                }
                MacLink.Destination.Handled -> Unit
                MacLink.Destination.Notebook -> if (prefs.getString("speech.hostedRoute.$id", null) in listOf(null, "classify") && prefs.getBoolean("speech.analyze.$id", false)) CloudNotebook.queueCapture(ctx, entry, pressed)
            }
        }
        if (named == null && (target?.startsWith("ask:") == true || target?.startsWith("command:") == true)) {
            try { Recall.fromRing(ctx, target, entry, pressed) }
            catch (cancel: CancellationException) { throw cancel }
            catch (error: Exception) {
                prefs.edit().putString("cloud.error", if (error is CloudFailure) error.message else "Couldn’t recall from this recording. Check your server connection.").apply()
                if (error is java.io.IOException && (error !is CloudFailure || error.status == 429 || error.status >= 500 || error.status == 409 && runAttemptCount < 4)) return@withContext Result.retry()
            }
        } else if (named == null && target != null) jotringAgent.send(id, entry.text, target)
        check(prefs.edit().remove("audio.$id").remove("speech.hostedRoute.$id").remove("speech.analyze.$id").remove("speech.vocabulary.$id").remove("speech.waitingPage.$id").remove("speech.page.$id").remove("speech.gesture.$id").remove("speech.field.$id").remove("speech.peer.$id").remove("speech.routed.$id").remove("speech.issue").commit())
        Result.success()
    }
}
