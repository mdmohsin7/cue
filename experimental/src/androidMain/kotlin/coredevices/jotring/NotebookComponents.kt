package coredevices.jotring

import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.activity.compose.BackHandler
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.*
import coredevices.ring.R

@Composable internal fun NotebookScreen(title: String?, back: (() -> Unit)? = null,
    subtitle: (@Composable () -> Unit)? = null, actions: @Composable RowScope.() -> Unit = {}, content: @Composable ColumnScope.() -> Unit) {
    if (title == null) {
        Column(Modifier.fillMaxSize(), content = content)
        return
    }
    Column(Modifier.fillMaxSize().padding(horizontal = 24.dp)) {
        Row(Modifier.fillMaxWidth().heightIn(min = if (back == null) 76.dp else 64.dp), verticalAlignment = Alignment.CenterVertically) {
            if (back != null) {
                IconButton(onClick = back) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Navigate back") }
                Spacer(Modifier.width(4.dp))
            }
            Column(Modifier.weight(1f)) {
                Text(title, Modifier.semantics { heading() }, fontSize = if (back == null) 32.sp else 24.sp,
                    fontWeight = if (back == null) FontWeight.Bold else FontWeight.SemiBold, letterSpacing = (-0.7).sp)
                subtitle?.invoke()
            }
            actions()
        }
        content()
    }
}

@Composable internal fun NotebookSearch(query: String, update: (String) -> Unit) {
    val requester = remember { FocusRequester() }
    val focus = LocalFocusManager.current
    val keyboard = LocalSoftwareKeyboardController.current
    var focused by remember { mutableStateOf(false) }
    val active = focused || query.isNotEmpty()
    val colors = MaterialTheme.colorScheme
    fun cancel() {
        update("")
        focus.clearFocus()
    }
    BackHandler(enabled = active) { cancel() }
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        BasicTextField(query, update,
            modifier = Modifier.weight(1f).focusRequester(requester).onFocusChanged { focused = it.isFocused },
            singleLine = true, textStyle = MaterialTheme.typography.bodyLarge.copy(color = colors.onSurface),
            cursorBrush = SolidColor(colors.primary), keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
            keyboardActions = KeyboardActions(onSearch = { focus.clearFocus() }),
            decorationBox = { inner ->
                Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(colors.surfaceVariant)
                    .heightIn(min = 48.dp).padding(start = 14.dp), verticalAlignment = Alignment.CenterVertically) {
                    Icon(Icons.Outlined.Search, null, tint = colors.onSurfaceVariant)
                    Box(Modifier.weight(1f).padding(horizontal = 10.dp)) {
                        if (query.isEmpty()) Text("Search notes", color = colors.onSurfaceVariant)
                        inner()
                    }
                    if (query.isNotEmpty()) IconButton(onClick = {
                        update("")
                        requester.requestFocus()
                        keyboard?.show()
                    }) { Icon(Icons.Outlined.Close, "Clear search") }
                }
            })
        if (active) TextButton(onClick = ::cancel) { Text("Cancel") }
    }
}

@Composable internal fun RingPlate(paired: Boolean, expanded: Boolean, activity: String = "idle", open: (() -> Unit)? = null) {
    val shape = RoundedCornerShape(14.dp)
    val target = if (open == null) Modifier else Modifier.clickable(role = Role.Button, onClickLabel = "Open ring details", onClick = open)
    Row(Modifier.fillMaxWidth().clip(shape).background(Color(0xFF282828)).then(target)
        .padding(horizontal = if (expanded) 22.dp else 20.dp, vertical = if (expanded) 14.dp else 12.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(7.dp)) {
            Text("Index 01", color = Color.White, fontSize = if (expanded) 32.sp else 21.sp, fontWeight = FontWeight.SemiBold)
            Row(verticalAlignment = Alignment.CenterVertically) {
                Spacer(Modifier.size(7.dp).background(if (paired) Color(0xFFFF9B71) else Color.LightGray, CircleShape))
                Spacer(Modifier.width(7.dp))
                Text(if (activity == "recording") "Recording on ring" else if (activity == "transcribing") "Transcribing…" else if (paired) "Paired" else if (expanded) "Not paired" else "Pair your ring",
                    color = Color(0xFFE2E1DA), style = MaterialTheme.typography.bodySmall)
            }
        }
        Image(painterResource(R.drawable.jotring_index), null, Modifier.size(if (expanded) 112.dp else 66.dp))
    }
}

@Composable internal fun MacStatusButton(mac: MacLink.Presence, open: () -> Unit) {
    IconButton(onClick = open) {
        Box {
            Icon(Icons.Outlined.LaptopMac, "${mac.name}, ${mac.label}")
            val mark = when (mac.label) {
                "Connected" -> Icons.Outlined.Check
                "Unavailable" -> Icons.Outlined.Remove
                else -> Icons.Outlined.MoreHoriz
            }
            Icon(mark, null, Modifier.align(Alignment.BottomEnd).offset(x = 3.dp, y = 2.dp)
                .size(12.dp).background(MaterialTheme.colorScheme.onSurface, CircleShape).padding(1.dp),
                tint = MaterialTheme.colorScheme.surface)
        }
    }
}

@Composable internal fun SectionTitle(title: String) {
    Text(title, Modifier.semantics { heading() }.padding(bottom = 8.dp), fontSize = 19.sp, fontWeight = FontWeight.SemiBold)
}

@Composable internal fun Detail(label: String, value: String) {
    Row(Modifier.fillMaxWidth().padding(vertical = 12.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(label, Modifier.weight(0.48f), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Spacer(Modifier.width(12.dp))
        Text(value, Modifier.weight(0.52f), fontSize = 13.sp, fontFamily = FontFamily.Monospace, textAlign = TextAlign.End)
    }
    HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
}

@Composable internal fun ControlRow(title: String, icon: ImageVector, detail: String? = null,
    destructive: Boolean = false, enabled: Boolean = true, opensScreen: Boolean = false, click: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val ink = if (!enabled) colors.onSurface.copy(alpha = 0.45f) else if (destructive) colors.error else colors.onSurface
    Row(Modifier.fillMaxWidth().clickable(enabled = enabled, role = Role.Button, onClick = click)
        .heightIn(min = 54.dp).padding(horizontal = 12.dp, vertical = 9.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(13.dp)) {
        Icon(icon, null, Modifier.size(22.dp), tint = ink)
        Column(Modifier.weight(1f)) {
            Text(title, color = ink, fontSize = 16.sp, fontWeight = FontWeight.Medium)
            if (detail != null) Text(detail, color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
        }
        if (opensScreen) Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, null, Modifier.size(20.dp), tint = colors.onSurfaceVariant)
    }
}

@Composable internal fun Panel(content: @Composable ColumnScope.() -> Unit) {
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(MaterialTheme.colorScheme.surfaceVariant), content = content)
}
