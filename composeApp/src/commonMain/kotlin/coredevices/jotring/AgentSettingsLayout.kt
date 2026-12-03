package coredevices.jotring

import coreapp.composeapp.generated.resources.Res
import coredevices.util.sha256

private data class AgentLayout(val file: String, val title: String, val renderArgument: String = "next")

// Use the plugin's own page if an update changes its form or how it renders account state.
private val layouts = mapOf(
    "1f59e44b072b83ae6d4f7efcf85c47503802d33cb9dd8c992e0507e376787547" to AgentLayout("grok", "Grok Bot"),
    "da74930c2e4d49188b5e10349d3a960548b3ba46b5da21bf6021e06a18285007" to AgentLayout("chatgpt", "ChatGPT"),
    "64a6877ffbe7b296fb3f7c081ae5c39702491bab50f01306c454b9e4df5755ed" to AgentLayout("claude", "Claude"),
    "b3cd40d583c367c5e27fc425e122318aba1591e2dd9ee20e6e0207d581c4dbad" to AgentLayout("muse", "Muse", "result"),
)

internal suspend fun agentSettingsLayout(html: String): String {
    val layout = layouts[sha256(html.encodeToByteArray()).toHexString()] ?: return html
    val css = Res.readBytes("files/agent-settings.css").decodeToString()
    val body = Res.readBytes("files/${layout.file}-settings.html").decodeToString()
    val render = "function render(${layout.renderArgument}) {"
    // Plugin cleanup also calls render() using its initial, signed-out defaults. Reveal
    // the form only when a real state arrives. Permission and status messages stay visible.
    var script = html.substringAfter("<script>").replace(render,
        "$render\n  if (${layout.renderArgument}) document.querySelector('main').removeAttribute('data-pending');")
    if (layout.file == "grok") {
        // Account status includes the saved bot name before the live list arrives.
        script = script.replace("""new Option("No bots yet. Create one in Grok Bot.", "")""",
            """new Option(Array.isArray(state.bots) ? "No bots yet. Create one in Grok Bot." : (state.defaultName || "Loading bots…"), "")""")
    }
    if (layout.file == "chatgpt") {
        script = script.replace("$('account').ontoggle = () => { if ($('account').open",
            "$('computerSettings').ontoggle = () => { if ($('computerSettings').open")
    }
    val project = if (layout.file == "grok") "grok-bot" else layout.file
    val service = if (layout.file == "grok") "Grok Bot through Cursor" else layout.title
    return """
        <!doctype html><html lang="en"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>${layout.title} settings</title><style>$css</style></head><body><main data-pending>
        <p id="blocked" role="alert" hidden></p>$body
        <p id="status" role="status" aria-live="polite">Checking account…</p>
        <footer>This plugin uses an unofficial API to connect to $service.
        <a href="https://github.com/coredevices/pebble-apps/tree/main/$project" target="_blank" rel="noopener">View source</a></footer>
        </main><script>$script
    """.trimIndent()
}
