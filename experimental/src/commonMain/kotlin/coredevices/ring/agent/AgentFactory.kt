package coredevices.ring.agent

import coredevices.indexai.agent.Agent
import coredevices.indexai.data.entity.ConversationMessageDocument
import coredevices.ring.database.Preferences
import coredevices.util.emailOrNull
import dev.gitlive.firebase.Firebase
import dev.gitlive.firebase.auth.auth
import org.koin.core.component.KoinComponent
import org.koin.core.component.get
import org.koin.core.component.inject
import org.koin.core.parameter.parametersOf

class AgentFactory: KoinComponent {
    private val prefs by inject<Preferences>()

    private val signedIn get() = Firebase.auth.currentUser?.emailOrNull != null

    private fun remote(conversation: List<ConversationMessageDocument>): Agent =
        get<IndexAgentNenya> { parametersOf(conversation, prefs.defaultCaptureType.value) }

    fun createForChatMode(
        mode: ChatMode,
        existingConversation: List<ConversationMessageDocument> = emptyList()
    ): Agent {
        return when (mode) {
            ChatMode.Normal -> {
                if (!signedIn) throw AgentAuthenticationException("Sign in to use the online Index agent")
                remote(existingConversation)
            }
            // A saved offline-only choice must never forward a conversation to a server.
            ChatMode.Local -> throw IllegalStateException("The legacy offline Index agent is unavailable in Jotring")
            // Always online, because, well, search
            ChatMode.Search -> {
                if (!signedIn) {
                    throw AgentAuthenticationException("User must be authenticated to use search mode")
                }
                get<SearchAgentNenya> { parametersOf(existingConversation) }
            }
        }
    }
}

class AgentAuthenticationException(message: String): Exception(message)

sealed interface ChatMode {
    /** The online Index agent. */
    data object Normal : ChatMode
    /** Retained for previously saved offline-only routes. */
    data object Local : ChatMode
    data object Search : ChatMode
}
