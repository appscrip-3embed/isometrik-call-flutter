package io.isometrik.isometrik_flutter_call

import android.media.AudioManager
import android.media.ToneGenerator
import android.os.Handler
import android.os.Looper
import android.util.Log

/**
 * Call progress tones for the caller: ringback while the other phone rings,
 * busy when the call is declined and a short tone when the other side hangs up.
 *
 * Tones play on the voice-call stream, so they follow the route the call uses
 * (earpiece, speaker, Bluetooth). Before the call's audio is set up (dialling a
 * video call), a speaker tone uses the media stream instead: the voice-call
 * stream would play from the earpiece then. The audio mode is never changed
 * here: flutter_webrtc's AudioSwitch owns it and saves / restores it.
 */
internal object IsometrikCallTonePlayer {
    private const val TAG = "IsmCallTone"
    private const val VOLUME = 80

    private val handler = Handler(Looper.getMainLooper())
    private var generator: ToneGenerator? = null
    private var releaseRunnable: Runnable? = null

    /**
     * @param speaker the call is on the loudspeaker (video calls).
     * @param callAudioActive the audio mode is already `MODE_IN_COMMUNICATION`.
     * @return false for an unknown [tone].
     */
    fun play(tone: String, speaker: Boolean = false, callAudioActive: Boolean = true): Boolean {
        val (type, durationMs) = when (tone) {
            // Continuous 440 + 480 Hz, 2 s on / 4 s off until stopped.
            "ringback" -> ToneGenerator.TONE_SUP_RINGTONE to -1
            "busy" -> ToneGenerator.TONE_SUP_BUSY to 3000
            // Three short descending tones.
            "ended" -> ToneGenerator.TONE_CDMA_CALLDROP_LITE to 600
            else -> return false
        }
        stop()
        try {
            val g = ToneGenerator(streamFor(speaker, callAudioActive), VOLUME)
            generator = g
            g.startTone(type, durationMs)
            if (durationMs > 0) {
                // Release after the tone so the native resources are not held.
                val r = Runnable { if (generator === g) stop() }
                releaseRunnable = r
                handler.postDelayed(r, durationMs + 200L)
            }
        } catch (t: Throwable) {
            // ToneGenerator throws when the audio system is out of resources.
            Log.w(TAG, "tone $tone failed", t)
            stop()
        }
        return true
    }

    /** The stream that reaches the user: see the class comment. */
    internal fun streamFor(speaker: Boolean, callAudioActive: Boolean): Int =
        if (speaker && !callAudioActive) AudioManager.STREAM_MUSIC else AudioManager.STREAM_VOICE_CALL

    fun stop() {
        releaseRunnable?.let { handler.removeCallbacks(it) }
        releaseRunnable = null
        val g = generator ?: return
        generator = null
        try {
            g.stopTone()
        } catch (_: Throwable) {
        }
        try {
            g.release()
        } catch (_: Throwable) {
        }
    }
}
