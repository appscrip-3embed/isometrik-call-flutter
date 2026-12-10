package io.isometrik.isometrik_flutter_call

import io.isometrik.isometrik_flutter_call.IsometrikEngineRouter.Engine
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

internal class IsometrikEngineRouterTest {
    private val fcmBackground = Engine(hasActivity = false, isListening = true)
    private val idleBackground = Engine(hasActivity = false, isListening = false)
    private val ui = Engine(hasActivity = true, isListening = true)

    @Test
    fun theUiEngineWinsWhenItExists() {
        assertEquals(1, IsometrikEngineRouter.pick(listOf(fcmBackground, ui), uiOnly = false))
        assertEquals(1, IsometrikEngineRouter.pick(listOf(fcmBackground, ui), uiOnly = true))
    }

    @Test
    fun declineGoesToTheListeningBackgroundEngineWhenTheAppIsClosed() {
        assertEquals(1, IsometrikEngineRouter.pick(listOf(idleBackground, fcmBackground), uiOnly = false))
    }

    @Test
    fun answerWaitsForTheUiEngine() {
        assertEquals(-1, IsometrikEngineRouter.pick(listOf(fcmBackground), uiOnly = true))
    }

    @Test
    fun noListenerHoldsTheEvent() {
        assertEquals(-1, IsometrikEngineRouter.pick(listOf(idleBackground), uiOnly = false))
        assertEquals(-1, IsometrikEngineRouter.pick(emptyList(), uiOnly = false))
    }

    @Test
    fun acceptIntentIsActedOnOnceAndOnlyWhenFresh() {
        val now = 1_000_000L
        val max = 180_000L
        assertTrue(IsometrikEngineRouter.isFreshAccept(now - 5_000, now, false, false, max))
        // Re-created Activity / second delivery.
        assertFalse(IsometrikEngineRouter.isFreshAccept(now - 5_000, now, false, true, max))
        // Restored from Recents later.
        assertFalse(IsometrikEngineRouter.isFreshAccept(now - 5_000, now, true, false, max))
        assertFalse(IsometrikEngineRouter.isFreshAccept(now - max - 1, now, false, false, max))
        // No timestamp, or a clock that went backwards.
        assertFalse(IsometrikEngineRouter.isFreshAccept(0L, now, false, false, max))
        assertFalse(IsometrikEngineRouter.isFreshAccept(now + 60_000, now, false, false, max))
    }
}
