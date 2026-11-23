package coredevices.jotring

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.Tune
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import coil3.compose.SubcomposeAsyncImage
import coredevices.pebble.ui.InstallReviewDialog
import coredevices.ring.agent.pebble_plugin.StorePlugin
import io.rebble.libpebblecommon.permissions.InstallReview
import io.rebble.libpebblecommon.permissions.domainOf

private val groupShape = RoundedCornerShape(16.dp)

@Composable
internal fun AgentGroup(content: @Composable ColumnScope.() -> Unit) {
    val colors = MaterialTheme.colorScheme
    Column(Modifier.fillMaxWidth().clip(groupShape)
        .background(colors.onSurface.copy(alpha = .055f).compositeOver(colors.surface)), content = content)
}

@Composable
internal fun AgentSectionTitle(text: String) {
    Text(text, style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold,
        color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(start = 4.dp, bottom = 8.dp))
}

@Composable
private fun AgentMark(name: String, url: String?, size: Dp) {
    val colors = MaterialTheme.colorScheme
    Box(Modifier.size(size).clip(RoundedCornerShape(size * .24f)).background(colors.surface), contentAlignment = Alignment.Center) {
        val fallback: @Composable () -> Unit = {
            Text(name.take(1).uppercase(), style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
        }
        if (url == null) fallback()
        else SubcomposeAsyncImage(model = url, contentDescription = null, modifier = Modifier.fillMaxSize(),
            loading = { Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { fallback() } },
            error = { Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { fallback() } })
    }
}

@Composable
internal fun AgentConnectionRow(name: String, icon: String?, connected: Boolean, canManage: Boolean,
                               choose: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    Row(Modifier.fillMaxWidth().heightIn(min = 66.dp).padding(horizontal = 14.dp), verticalAlignment = Alignment.CenterVertically) {
        AgentMark(name, icon, 38.dp)
        Spacer(Modifier.width(12.dp))
        Column(Modifier.weight(1f)) {
            Text(name, style = MaterialTheme.typography.bodyLarge, fontWeight = FontWeight.Medium)
            if (connected) Text("Connected", style = MaterialTheme.typography.bodySmall,
                color = colors.onSurfaceVariant)
        }
        if (!connected || canManage) {
            TextButton(onClick = choose, colors = ButtonDefaults.textButtonColors(contentColor = if (connected) colors.primary else colors.onSurface)) {
                Text(if (connected) "Manage" else "Connect", modifier = Modifier.clip(RoundedCornerShape(9.dp))
                    .background(colors.onSurface.copy(alpha = .08f)).padding(horizontal = 13.dp, vertical = 6.dp),
                    style = MaterialTheme.typography.labelLarge)
            }
        }
    }
}

@Composable
internal fun DestinationLink(title: String, expanded: Boolean, click: () -> Unit) {
    Row(Modifier.fillMaxWidth().clickable(role = Role.Button, onClick = click).heightIn(min = 54.dp)
        .padding(horizontal = 16.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) {
            Text(title, style = MaterialTheme.typography.bodyLarge)
        }
        Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, if (expanded) "Collapse" else "Expand", modifier = Modifier.rotate(if (expanded) 90f else 0f), tint = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun AgentAccessSheet(plugin: StorePlugin, review: InstallReview, answer: (Map<String, Boolean?>?) -> Unit) {
    // Only batch explicit, named-site access. Other scopes retain their individual policy controls.
    val (requiredSites, optionalSites) = review.toReview.partition(review::isRequired)
    val simple = review.automatic.isEmpty() && requiredSites.isNotEmpty() &&
        review.toReview.all { !domainOf(it).isNullOrBlank() }
    var granular by remember(review) { mutableStateOf(false) }
    if (granular || !simple) {
        InstallReviewDialog(review, answer)
        return
    }
    val optional = remember(review) { mutableStateMapOf<String, Boolean>() }
    val colors = MaterialTheme.colorScheme
    ModalBottomSheet(onDismissRequest = { answer(null) }, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = colors.surface, contentColor = colors.onSurface, dragHandle = { BottomSheetDefaults.DragHandle() }) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(start = 24.dp, end = 24.dp, bottom = 20.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                AgentMark(plugin.title, plugin.iconUrl, 48.dp)
                Spacer(Modifier.weight(1f))
                IconButton(onClick = { answer(null) }) { Icon(Icons.Outlined.Close, "Cancel connection") }
            }
            Spacer(Modifier.height(14.dp))
            Text("Connect ${plugin.title}", style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.SemiBold)
            Spacer(Modifier.height(6.dp))
            Text("This plugin needs access to the following sites.", color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
            Spacer(Modifier.height(18.dp))
            AgentGroup {
                requiredSites.forEachIndexed { index, key ->
                    if (index > 0) HorizontalDivider(Modifier.padding(horizontal = 15.dp), color = colors.onSurface.copy(alpha = .09f))
                    Column(Modifier.fillMaxWidth().padding(horizontal = 15.dp, vertical = 11.dp)) {
                        Text(domainOf(key).orEmpty(), style = MaterialTheme.typography.bodyLarge, fontWeight = FontWeight.Medium)
                        review.reasonFor(key)?.takeIf { it.isNotBlank() }?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant) }
                    }
                }
            }
            if (optionalSites.isNotEmpty()) {
                Spacer(Modifier.height(14.dp))
                AgentSectionTitle("Optional access")
                AgentGroup {
                    optionalSites.forEach { key ->
                        Row(Modifier.fillMaxWidth().padding(14.dp), verticalAlignment = Alignment.CenterVertically) {
                            Column(Modifier.weight(1f)) {
                                Text(domainOf(key).orEmpty(), style = MaterialTheme.typography.bodyMedium)
                                review.reasonFor(key)?.let { Text(it, color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodySmall) }
                            }
                            Switch(checked = optional[key] == true, onCheckedChange = { optional[key] = it })
                        }
                    }
                }
            }
            TextButton(onClick = { granular = true }) { Text("Review individual permissions") }
            Button(onClick = { answer(requiredSites.associateWith { true } + optional.toMap()) }, modifier = Modifier.fillMaxWidth().heightIn(min = 50.dp),
                shape = RoundedCornerShape(13.dp)) { Text("Allow and continue", fontWeight = FontWeight.SemiBold) }
        }
    }
}
