package coredevices.jotring

import android.media.AudioAttributes
import android.media.MediaMetadataRetriever
import android.media.MediaPlayer
import android.widget.Toast
import androidx.compose.material3.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.ui.Alignment
import androidx.compose.ui.semantics.*
import kotlinx.coroutines.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Stop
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
    fun position(): Int = runCatching { player?.currentPosition ?: 0 }.getOrDefault(0)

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
    var duration by remember(id) { mutableIntStateOf(0) }
    var elapsed by remember(id, playing) { mutableIntStateOf(0) }
    LaunchedEffect(playing) {
        if (playing) while (isActive) { elapsed = playback.position(); delay(250) }
    }
    LaunchedEffect(id) {
        try {
            val audio = withContext(Dispatchers.IO) { speechFile(ctx, id) }
            file = audio
            duration = withContext(Dispatchers.IO) {
                val reader = MediaMetadataRetriever()
                try {
                    reader.setDataSource(audio.absolutePath)
                    reader.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toIntOrNull() ?: 0
                } finally { reader.release() }
            }
        } catch (cancel: CancellationException) { throw cancel }
        catch (_: Exception) { unavailable = file == null }
    }
    val label = if (playing) "Stop playback" else "Play recording"
    Surface(onClick = {
        file?.let { audio -> playback.toggle(id, audio) {
            Toast.makeText(ctx, "Couldn’t play this recording.", Toast.LENGTH_SHORT).show()
        } }
    }, enabled = file != null, color = MaterialTheme.colorScheme.secondaryContainer, contentColor = MaterialTheme.colorScheme.onSecondaryContainer, shape = MaterialTheme.shapes.large,
        modifier = Modifier.fillMaxWidth().semantics { contentDescription = if (unavailable) "Audio unavailable" else label }) {
        Row(Modifier.heightIn(min = 56.dp).padding(horizontal = 18.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(14.dp)) {
            Icon(if (playing) Icons.Filled.Stop else Icons.Filled.PlayArrow, null)
            if (unavailable) Text("Audio unavailable", style = MaterialTheme.typography.bodySmall)
            else {
                LinearProgressIndicator(progress = { (elapsed.toFloat() / duration.coerceAtLeast(1)).coerceIn(0f, 1f) },
                    modifier = Modifier.weight(1f), color = MaterialTheme.colorScheme.primary, trackColor = MaterialTheme.colorScheme.outlineVariant)
                val seconds = (if (playing) elapsed else duration) / 1000
                Text(if (duration > 0) "%d:%02d".format(seconds / 60, seconds % 60) else "—",
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }
}
