/// Ringing incoming call shown by the in-app incoming UI.
///
/// Used when CallKit is off (`usePushKit: false` on iOS): the SDK has no system
/// incoming screen there, so the host shows [IsometrikIncomingCallPage].
///
/// For a group call, [callerName] is the **group name** and [callerImageUrl]
/// the group photo; [initiatorName] is the person who started the call.
class IsometrikIncomingCall {
  const IsometrikIncomingCall({
    required this.meetingId,
    required this.callerName,
    required this.hasVideo,
    this.callerImageUrl,
    this.isGroupCall = false,
    this.initiatorName,
  });

  final String meetingId;
  final String callerName;
  final String? callerImageUrl;
  final bool hasVideo;
  final bool isGroupCall;
  final String? initiatorName;
}
