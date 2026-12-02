package coredevices.jotring

import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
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
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.activity.compose.BackHandler
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.*
import coredevices.ring.R

@OptIn(ExperimentalMaterial3Api::class)
@Composable internal fun NotebookScreen(title: String?, back: (() -> Unit)? = null, content: @Composable ColumnScope.() -> Unit) {
    Column(Modifier.fillMaxSize()) {
        if (title != null) {
            TopAppBar(title = { Text(title, Modifier.semantics { heading() }) },
                navigationIcon = { if (back != null) IconButton(onClick = back) {
                    Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Navigate back")
                } }, windowInsets = WindowInsets(0, 0, 0, 0))
        }
        Column(Modifier.fillMaxWidth().weight(1f).padding(horizontal = if (title == null) 0.dp else 16.dp), content = content)
    }
}

@Composable internal fun NotebookSearch(query: String, update: (String) -> Unit, onActive: (Boolean) -> Unit) {
    val requester = remember { FocusRequester() }
    val focus = LocalFocusManager.current
    val keyboard = LocalSoftwareKeyboardController.current
    var focused by remember { mutableStateOf(false) }
    val active = focused || query.isNotEmpty()
    LaunchedEffect(active) { onActive(active) }
    val colors = MaterialTheme.colorScheme
    fun cancel() {
        update("")
        focus.clearFocus()
    }
    BackHandler(enabled = active) { cancel() }
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        TextField(query, update, modifier = Modifier.weight(1f).focusRequester(requester).onFocusChanged { focused = it.isFocused },
            singleLine = true, shape = CircleShape, placeholder = { Text("Search library") },
            leadingIcon = { if (active) IconButton(onClick = ::cancel) {
                Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Close search")
            } else Icon(Icons.Outlined.Search, null) },
            trailingIcon = if (query.isNotEmpty()) ({ IconButton(onClick = {
                update(""); requester.requestFocus(); keyboard?.show()
            }) { Icon(Icons.Outlined.Close, "Clear search") } }) else null,
            colors = TextFieldDefaults.colors(focusedContainerColor = colors.surfaceContainerHigh,
                unfocusedContainerColor = colors.surfaceContainerHigh, focusedIndicatorColor = Color.Transparent,
                unfocusedIndicatorColor = Color.Transparent),
            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
            keyboardActions = KeyboardActions(onSearch = { focus.clearFocus() }))

    }
}

@Composable internal fun RingPortrait(paired: Boolean) {
    val colors = MaterialTheme.colorScheme
    Surface(shape = MaterialTheme.shapes.extraLarge, color = colors.secondaryContainer) {
        Row(Modifier.fillMaxWidth().padding(20.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Text("Index 01", Modifier.semantics { heading() }, style = MaterialTheme.typography.headlineLarge)
                Text(if (paired) "Paired with this phone" else "Not paired", style = MaterialTheme.typography.bodyMedium)
            }
            Image(painterResource(R.drawable.jotring_index), null, Modifier.size(100.dp))
        }
    }
}

@Composable internal fun SectionTitle(title: String) {
    Text(title, Modifier.semantics { heading() }.padding(start = 16.dp, bottom = 8.dp),
        style = MaterialTheme.typography.titleSmall, color = MaterialTheme.colorScheme.primary)
}

@Composable internal fun Detail(label: String, value: String) {
    Row(Modifier.fillMaxWidth().padding(vertical = 12.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(label, Modifier.weight(0.48f), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Spacer(Modifier.width(12.dp))
        Text(value, Modifier.weight(0.52f), fontSize = 13.sp, textAlign = TextAlign.End)
    }
    HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
}

@Composable internal fun ControlRow(title: String, icon: ImageVector, detail: String? = null,
    destructive: Boolean = false, enabled: Boolean = true, opensScreen: Boolean = false, click: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val ink = if (!enabled) colors.onSurface.copy(alpha = 0.45f) else if (destructive) colors.error else colors.onSurface
    ListItem(modifier = Modifier.fillMaxWidth().clickable(enabled = enabled, role = Role.Button, onClick = click),
        colors = ListItemDefaults.colors(containerColor = Color.Transparent),
        headlineContent = { Text(title, color = ink) },
        supportingContent = detail?.let { { Text(it, color = colors.onSurfaceVariant) } },
        leadingContent = { Icon(icon, null, tint = if (enabled && !destructive) colors.primary else ink) },
        trailingContent = if (opensScreen) ({ Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, null,
            tint = colors.onSurfaceVariant) }) else null)
}

@Composable internal fun Panel(content: @Composable ColumnScope.() -> Unit) {
    Column(Modifier.fillMaxWidth().clip(MaterialTheme.shapes.extraLarge).background(MaterialTheme.colorScheme.surfaceContainer), content = content)
}
