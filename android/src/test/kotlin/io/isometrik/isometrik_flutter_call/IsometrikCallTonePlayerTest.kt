package io.isometrik.isometrik_flutter_call

import android.media.AudioManager
import kotlin.test.Test
import kotlin.test.assertEquals

internal class IsometrikCallTonePlayerTest {
    @Test
    fun dialingAVideoCallRingsOnTheSpeaker() {
        assertEquals(
            AudioManager.STREAM_MUSIC,
            IsometrikCallTonePlayer.streamFor(speaker = true, callAudioActive = false),
        )
    }

    @Test
    fun audioCallsAndLiveCallsFollowTheCallRoute() {
        assertEquals(
            AudioManager.STREAM_VOICE_CALL,
            IsometrikCallTonePlayer.streamFor(speaker = false, callAudioActive = false),
        )
        assertEquals(
            AudioManager.STREAM_VOICE_CALL,
            IsometrikCallTonePlayer.streamFor(speaker = true, callAudioActive = true),
        )
    }
}
