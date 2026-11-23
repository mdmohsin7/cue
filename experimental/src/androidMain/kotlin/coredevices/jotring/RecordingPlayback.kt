package coredevices.jotring

import android.media.AudioAttributes
import android.media.MediaPlayer
import android.widget.Toast
import androidx.compose.material3.Text
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Stop
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.width
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import java.io.File

internal class RecordingPlayback {
    var selected by mutableStateOf<String?>(null)
        private set
    private var player: MediaPlayer? = null

    fun stop() {
        val old = player
        player = null
        selected = null
        old?.release()
    }

    fun toggle(id: String, file: File, failed: () -> Unit) {
        val wasSelected = selected == id
        stop()
        if (wasSelected) return
        val next = MediaPlayer()
        player = next
        selected = id
        try {
            next.setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
            next.setOnPreparedListener { if (player === it) it.start() }
            next.setOnCompletionListener { if (player === it) stop() }
            next.setOnErrorListener { source, _, _ ->
                if (player === source) { stop(); failed() }
                true
            }
            next.setDataSource(file.absolutePath)
            next.prepareAsync()
        } catch (_: Exception) { stop(); failed() }
    }
}

@Composable internal fun rememberRecordingPlayback(page: String): RecordingPlayback {
    val playback = remember { RecordingPlayback() }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    DisposableEffect(lifecycle, page) {
        val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_STOP) playback.stop() }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer); playback.stop() }
    }
    return playback
}

@Composable internal fun PlayRecording(id: String, playback: RecordingPlayback) {
    val ctx = LocalContext.current
    val playing = playback.selected == id
    var file by remember(id) { mutableStateOf<File?>(null) }
    var unavailable by remember(id) { mutableStateOf(false) }
    LaunchedEffect(id) {
        try { file = speechFile(ctx, id) }
        catch (cancel: kotlinx.coroutines.CancellationException) { throw cancel }
        catch (_: Exception) { unavailable = true }
    }
    FilledTonalButton(enabled = file != null, onClick = {
        playback.toggle(id, file ?: return@FilledTonalButton) {
            Toast.makeText(ctx, "Couldn’t play this recording.", Toast.LENGTH_SHORT).show()
        }
    }) {
        Icon(if (playing) Icons.Filled.Stop else Icons.Filled.PlayArrow, null)
        Spacer(Modifier.width(8.dp))
        Text(if (unavailable) "Audio unavailable" else if (playing) "Stop playback" else "Play recording")
    }
}
