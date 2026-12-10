package io.isometrik.isometrik_flutter_call

import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.mockito.ArgumentMatchers.anyString
import org.mockito.ArgumentMatchers.isNull
import org.mockito.Mockito
import kotlin.test.Test

/*
 * JVM unit tests for the Kotlin side. Run from `example/android/` with
 * `./gradlew :isometrik_flutter_call:testDebugUnitTest`.
 */
internal class IsometrikFlutterCallPluginTest {
    private fun call(method: String, args: Any? = null): MethodChannel.Result {
        val plugin = IsometrikFlutterCallPlugin()
        val result: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(MethodCall(method, args), result)
        return result
    }

    @Test
    fun unknownMethod_isNotImplemented() {
        Mockito.verify(call("getPlatformVersion")).notImplemented()
    }

    @Test
    fun iosOnlyMethods_succeedAsNoOps() {
        for (method in listOf("registerForVoipPushes", "iosEndVoipCallAudio", "clearIosPushKitDiagnostics")) {
            Mockito.verify(call(method)).success(null)
        }
    }

    @Test
    fun reportIncomingCall_requiresCallerAndCallId() {
        Mockito.verify(call("reportIncomingCall", mapOf("callerName" to "")))
            .error(Mockito.eq("invalid_args"), anyString(), isNull())
    }

    @Test
    fun startCallTone_rejectsUnknownTone() {
        Mockito.verify(call("startCallTone", mapOf("tone" to "fanfare")))
            .error(Mockito.eq("invalid_args"), anyString(), isNull())
    }

    @Test
    fun endCurrentCall_withoutActiveCall_succeeds() {
        Mockito.verify(call("endCurrentCall", mapOf("reason" to "remoteEnded"))).success(null)
    }

    @Test
    fun nativeStrings_fallBackToEnglishAndIgnoreBlanks() {
        IsometrikNativeStrings.update(mapOf("hangUp" to "Raccrocher", "accept" to " "))
        kotlin.test.assertEquals("Raccrocher", IsometrikNativeStrings.hangUp)
        kotlin.test.assertEquals("Answer", IsometrikNativeStrings.accept)
        IsometrikNativeStrings.update(emptyMap<String, String>())
    }
}
