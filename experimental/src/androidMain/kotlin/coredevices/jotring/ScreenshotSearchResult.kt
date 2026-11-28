package coredevices.jotring

import android.graphics.Bitmap
import android.util.LruCache
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Image
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import java.io.IOException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

internal data class ScreenshotMatch(val title: String?, val before: String, val hit: String, val after: String)

internal fun screenshotMatch(text: String, description: String?, query: String): ScreenshotMatch? {
    if (query.isBlank()) return null
    val title = text.lineSequence().firstOrNull().orEmpty()
    for (source in listOfNotNull(description, text)) {
        val index = source.indexOf(query, ignoreCase = true)
        if (index < 0) continue
        val end = index + query.length
        val prefix = source.substring(0, index).substringAfterLast('\n').substringAfterLast('\r')
        val suffix = source.substring(end).substringBefore('\n').substringBefore('\r')
        val before = if (prefix.codePointCount(0, prefix.length) > 24) {
            val tail = prefix.substring(prefix.offsetByCodePoints(prefix.length, -24))
            "…" + tail.substring(tail.indexOfFirst(Char::isWhitespace).coerceAtLeast(0))
        } else prefix
        val after = if (suffix.codePointCount(0, suffix.length) > 74) {
            val head = suffix.substring(0, suffix.offsetByCodePoints(0, 74))
            head.take(head.indexOfLast(Char::isWhitespace).takeIf { it > 0 } ?: head.length) + "…"
        } else suffix
        return ScreenshotMatch(title.takeUnless { it.isBlank() || (source == text && index < it.length) },
            before, source.substring(index, end), after)
    }
    return null
}

private object Thumbnails : LruCache<String, Bitmap>(6 * 1024 * 1024) {
    override fun sizeOf(key: String, value: Bitmap) = value.byteCount
}

@Composable internal fun ScreenshotSearchResult(match: ScreenshotMatch, account: CloudAccount, id: String) {
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        ScreenshotThumbnail(account, id, Modifier.size(58.dp, 44.dp))
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
            match.title?.let { Text(it, style = MaterialTheme.typography.titleSmall, maxLines = 1, overflow = TextOverflow.Ellipsis) }
            Text(buildAnnotatedString {
                append(match.before)
                withStyle(SpanStyle(fontWeight = FontWeight.Bold)) { append(match.hit) }
                append(match.after)
            }, style = MaterialTheme.typography.bodyMedium, maxLines = 3, overflow = TextOverflow.Ellipsis)
        }
    }
}

@Composable internal fun ScreenshotThumbnail(account: CloudAccount, id: String, modifier: Modifier) {
    val key = account.owner + "/" + id
    val bitmap by produceState(Thumbnails.get(key), key) {
        if (value != null) return@produceState
        delay(150)
        try {
            val thumbnail = withContext(Dispatchers.IO) { CloudApi.windowImage(account, id, thumbnail = true) }
            Thumbnails.put(key, thumbnail)
            value = thumbnail
        } catch (_: IOException) { /* Keep the matching phrase readable offline. */ }
    }
    Box(modifier.clip(RoundedCornerShape(6.dp)).background(MaterialTheme.colorScheme.surfaceVariant),
        contentAlignment = Alignment.Center) {
        val image = bitmap
        if (image != null) Image(image.asImageBitmap(), "Screenshot", Modifier.fillMaxSize())
        else Icon(Icons.Outlined.Image, "Screenshot", Modifier.size(18.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}
