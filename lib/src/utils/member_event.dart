import '../models/models.dart';

/// True when [localUserId] is the member who left / declined in [meeting].
///
/// A decline names the decliner in `userId` / `senderId` only: its
/// `createdBy` / `initiatorIdentifier` is the caller, so falling back to them
/// would read the callee's decline as the caller's own. A leave keeps the
/// older fallbacks, which some payloads need.
///
/// Internal: not exported from the package.
bool isLocalMemberEvent(IsometrikMeeting meeting, String? localUserId) {
  if (localUserId == null || localUserId.isEmpty) return false;
  final direct = meeting.userId ?? meeting.senderId;
  final actor =
      meeting.meetingAction == IsometrikMeetingAction.joinRequestReject
      ? direct
      : direct ?? meeting.createdBy ?? meeting.initiatorIdentifier;
  return actor != null && actor == localUserId;
}
