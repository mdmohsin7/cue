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
import androidx.compose.material.icons.filled.Pause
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
    var playing by mutableStateOf(false)
        private set
    private var player: MediaPlayer? = null
    fun position(): Int = runCatching { player?.currentPosition ?: 0 }.getOrDefault(0)

    private var prepared = false
    fun seek(position: Int) {
        if (prepared) player?.seekTo(position)
    }
    fun stop() {
        prepared = false
        val old = player
        player = null
        playing = false
        selected = null
        old?.release()
    }

    fun toggle(id: String, file: File, startAt: Int, failed: () -> Unit) {
        if (selected == id) {
            val current = player ?: return
            if (playing) { current.pause(); playing = false }
            else if (prepared) { current.seekTo(startAt); current.start(); playing = true }
            return
        }
        stop()
        prepared = false
        val next = MediaPlayer()
        player = next
        selected = id
        try {
            next.setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
            next.setOnPreparedListener {
                if (player === it) { prepared = true; it.seekTo(startAt); it.start(); playing = true }
            }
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
    val playing = playback.selected == id && playback.playing
    var file by remember(id) { mutableStateOf<File?>(null) }
    var unavailable by remember(id) { mutableStateOf(false) }
    var duration by remember(id) { mutableIntStateOf(0) }
    var elapsed by remember(id) { mutableIntStateOf(0) }
    var dragging by remember(id) { mutableStateOf(false) }
    LaunchedEffect(playback.selected) {
        if (playback.selected == null) elapsed = 0
    }
    LaunchedEffect(playing, dragging) {
        if (playing && !dragging) while (isActive) { elapsed = playback.position(); delay(200) }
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
    Surface(color = MaterialTheme.colorScheme.secondaryContainer, shape = MaterialTheme.shapes.large) {
        Row(Modifier.fillMaxWidth().heightIn(min = 56.dp).padding(end = 16.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            IconButton(enabled = file != null, onClick = {
                file?.let { audio -> playback.toggle(id, audio, elapsed) {
                    Toast.makeText(ctx, "Couldn’t play this recording.", Toast.LENGTH_SHORT).show()
                } }
            }) { Icon(if (playing) Icons.Filled.Pause else Icons.Filled.PlayArrow,
                if (playing) "Pause recording" else "Play recording") }
            if (unavailable) Text("Audio unavailable") else {
                Slider(value = elapsed.coerceIn(0, duration).toFloat(), enabled = duration > 0,
                    onValueChange = { dragging = true; elapsed = it.toInt() },
                    onValueChangeFinished = { if (playback.selected == id) playback.seek(elapsed); dragging = false },
                    valueRange = 0f..duration.coerceAtLeast(1).toFloat(),
                    modifier = Modifier.weight(1f).semantics { contentDescription = "Recording position" })
                val seconds = (if (playing || elapsed > 0) elapsed else duration) / 1000
                Text("%d:%02d".format(seconds / 60, seconds % 60), style = MaterialTheme.typography.bodySmall)
            }
        }
    }
}
