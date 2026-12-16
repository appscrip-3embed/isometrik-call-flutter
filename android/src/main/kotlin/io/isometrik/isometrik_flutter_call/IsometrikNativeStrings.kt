package io.isometrik.isometrik_flutter_call

/**
 * Notification text from `IsometrikCallConfiguration.nativeStrings`, set by
 * `initialize`. Falls back to English before that.
 */
internal object IsometrikNativeStrings {
    @Volatile
    private var values: Map<String, String> = emptyMap()

    fun update(raw: Any?) {
        if (raw !is Map<*, *>) return
        values = raw.entries
            .mapNotNull { (k, v) ->
                val key = k as? String ?: return@mapNotNull null
                val value = (v as? String)?.takeIf { it.isNotBlank() } ?: return@mapNotNull null
                key to value
            }
            .toMap()
    }

    private fun get(key: String, fallback: String) = values[key] ?: fallback

    val incomingAudioCall get() = get("incomingAudioCall", "Incoming voice call")
    val incomingVideoCall get() = get("incomingVideoCall", "Incoming video call")
    val ongoingAudioCall get() = get("ongoingAudioCall", "Ongoing voice call")
    val ongoingVideoCall get() = get("ongoingVideoCall", "Ongoing video call")
    val accept get() = get("accept", "Answer")
    val decline get() = get("decline", "Decline")
    val hangUp get() = get("hangUp", "Hang up")
    val incomingCallsChannelName get() = get("incomingCallsChannelName", "Incoming calls")
    val ongoingCallsChannelName get() = get("ongoingCallsChannelName", "Ongoing calls")
    val screenSharingTitle get() = get("screenSharingTitle", "Sharing your screen")
    val screenSharingText get() =
        get("screenSharingText", "Your screen is visible to others in the call")
}
