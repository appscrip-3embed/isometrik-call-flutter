package io.isometrik.isometrik_flutter_call

/**
 * Which Flutter engine gets a call event the user or a timer caused.
 *
 * One app process can run several engines: the app's UI engine (attached to an
 * Activity) and background ones, such as firebase_messaging's engine that rings
 * for an FCM push. The call belongs to the process; this picks the engine whose
 * Dart side should act on it. Pure logic, unit-tested.
 */
internal object IsometrikEngineRouter {
    data class Engine(val hasActivity: Boolean, val isListening: Boolean)

    /**
     * @param uiOnly the event needs the UI engine (answering opens the call screen).
     * @return the index in [engines], or -1 to hold the event for the next UI engine.
     */
    fun pick(engines: List<Engine>, uiOnly: Boolean): Int {
        val ui = engines.indexOfLast { it.hasActivity }
        if (ui >= 0) return ui
        if (uiOnly) return -1
        return engines.indexOfLast { it.isListening }
    }

    /**
     * An Accept intent opens the app. Act on it once, never on a stale copy (the
     * Activity re-created, or the app restored from Recents later), and only when
     * it carries this ring's token: the launcher Activity is exported, so any app
     * could send an Accept intent to answer a call and open the microphone.
     */
    fun isFreshAccept(
        postedAtMillis: Long,
        nowMillis: Long,
        launchedFromHistory: Boolean,
        alreadyHandled: Boolean,
        maxAgeMillis: Long,
        tokenMatches: Boolean,
    ): Boolean {
        if (!tokenMatches) return false
        if (launchedFromHistory || alreadyHandled) return false
        if (postedAtMillis <= 0L) return false
        val age = nowMillis - postedAtMillis
        return age in 0..maxAgeMillis
    }

    /** Constant-time comparison of the Accept token. */
    fun tokensMatch(expected: String?, received: String?): Boolean {
        if (expected.isNullOrEmpty() || received.isNullOrEmpty()) return false
        return java.security.MessageDigest.isEqual(expected.toByteArray(), received.toByteArray())
    }
}
