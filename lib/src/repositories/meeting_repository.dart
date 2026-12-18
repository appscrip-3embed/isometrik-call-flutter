import '../api/isometrik_api_error.dart';
import '../api/isometrik_endpoints.dart';
import '../api/isometrik_http_client.dart';
import '../models/models.dart';

/// Mirrors Swift `ISMCallMeetingViewModel` meeting-related REST APIs.
class IsometrikMeetingRepository {
  IsometrikMeetingRepository(this._client);

  final IsometrikHttpClient _client;

  Future<IsometrikResult<List<IsometrikMeeting>>> getMeetings() async {
    final r = await _client.sendJson<IsometrikMeetingsList>(
      const IsometrikEndpoint(
        path: IsometrikApiPaths.meetingsList,
        method: IsometrikHttpMethod.get,
      ),
      decode: IsometrikMeetingsList.fromJson,
    );
    return r.when(
      success: (data) =>
          IsometrikSuccess(data.meetings ?? <IsometrikMeeting>[]),
      // The API answers an empty list with 404 "No meetings found.".
      failure: (e) => _isNoMeetingsFound(e)
          ? const IsometrikSuccess(<IsometrikMeeting>[])
          : IsometrikFailure(e),
    );
  }

  static bool _isNoMeetingsFound(IsometrikApiError e) =>
      e is IsometrikServerMessageError &&
      e.statusCode == 404 &&
      e.message.trim().toLowerCase().startsWith('no meetings found');

  /// [onLateSuccess] runs if the request timed out but the meeting was
  /// created anyway (see [IsometrikHttpClient.sendJson]).
  Future<IsometrikResult<IsometrikMeeting>> createMeeting({
    required IsometrikCreateMeetingRequest body,
    void Function(IsometrikMeeting meeting)? onLateSuccess,
  }) async {
    return _client.sendJson<IsometrikMeeting>(
      const IsometrikEndpoint(
        path: IsometrikApiPaths.createMeeting,
        method: IsometrikHttpMethod.post,
      ),
      body: body.toJson(),
      decode: IsometrikMeeting.fromJson,
      onLateSuccess: onLateSuccess,
    );
  }

  Future<IsometrikResult<IsometrikMeeting>> rejectCall({
    required String meetingId,
    required String deviceId,
  }) async {
    final body = IsometrikStartPublishingRequest(
      meetingId: meetingId,
      deviceId: deviceId,
    );
    return _client.sendJson<IsometrikMeeting>(
      const IsometrikEndpoint(
        path: IsometrikApiPaths.rejectMeeting,
        method: IsometrikHttpMethod.post,
      ),
      body: body.toJson(),
      decode: IsometrikMeeting.fromJson,
    );
  }

  /// [onLateSuccess] runs if the request timed out but the accept went
  /// through anyway (see [IsometrikHttpClient.sendJson]).
  Future<IsometrikResult<IsometrikMeeting>> acceptCall({
    required String meetingId,
    required String deviceId,
    void Function(IsometrikMeeting meeting)? onLateSuccess,
  }) async {
    final body = IsometrikStartPublishingRequest(
      meetingId: meetingId,
      deviceId: deviceId,
    );
    return _client.sendJson<IsometrikMeeting>(
      const IsometrikEndpoint(
        path: IsometrikApiPaths.acceptMeeting,
        method: IsometrikHttpMethod.post,
      ),
      body: body.toJson(),
      decode: IsometrikMeeting.fromJson,
      onLateSuccess: onLateSuccess,
    );
  }

  Future<IsometrikResult<IsometrikMeeting>> startPublishing({
    required String meetingId,
    required String deviceId,
  }) async {
    final body = IsometrikStartPublishingRequest(
      meetingId: meetingId,
      deviceId: deviceId,
    );
    return _client.sendJson<IsometrikMeeting>(
      const IsometrikEndpoint(
        path: IsometrikApiPaths.startPublishing,
        method: IsometrikHttpMethod.post,
      ),
      body: body.toJson(),
      decode: IsometrikMeeting.fromJson,
    );
  }

  Future<IsometrikResult<Null>> leaveMeeting({
    required String meetingId,
  }) async {
    final r = await _client.sendJson<IsometrikMeetingAck>(
      IsometrikEndpoint(
        path: IsometrikApiPaths.leaveMeetingPath,
        method: IsometrikHttpMethod.delete,
        query: <String, String>{'meetingId': meetingId},
      ),
      decode: IsometrikMeetingAck.fromJson,
    );
    return r.when(
      success: (_) => const IsometrikSuccess<Null>(null),
      failure: IsometrikFailure.new,
    );
  }

  /// `GET /meetings/v1/members` — everyone invited to [meetingId].
  Future<IsometrikResult<IsometrikMeetingMembersList>> getMeetingMembers({
    required String meetingId,
  }) {
    return _client.sendJson<IsometrikMeetingMembersList>(
      IsometrikEndpoint(
        path: IsometrikApiPaths.meetingMembers,
        method: IsometrikHttpMethod.get,
        query: <String, String>{'meetingId': meetingId},
      ),
      decode: IsometrikMeetingMembersList.fromJson,
    );
  }

  /// `GET /meetings/v1/eligible/members` — users who can be added.
  Future<IsometrikResult<List<IsometrikEligibleMember>>> getEligibleMembers({
    required String meetingId,
    String? searchTag,
    int skip = 0,
    int limit = 20,
  }) async {
    final tag = searchTag?.trim() ?? '';
    final r = await _client.sendJson<IsometrikEligibleMembersList>(
      IsometrikEndpoint(
        path: IsometrikApiPaths.eligibleMeetingMembers,
        method: IsometrikHttpMethod.get,
        query: <String, String>{
          'meetingId': meetingId,
          'skip': '$skip',
          'limit': '$limit',
          if (tag.isNotEmpty) 'searchTag': tag,
        },
      ),
      decode: IsometrikEligibleMembersList.fromJson,
    );
    return r.when(
      success: (data) => IsometrikSuccess(data.members),
      failure: IsometrikFailure.new,
    );
  }

  /// `PUT /meetings/v1/members` — add [memberIds] to [meetingId].
  ///
  /// The server routes only GET / PUT here; POST returns "Endpoint not found".
  Future<IsometrikResult<Null>> addMeetingMembers({
    required String meetingId,
    required List<String> memberIds,
  }) async {
    final r = await _client.sendJson<IsometrikMeetingAck>(
      const IsometrikEndpoint(
        path: IsometrikApiPaths.meetingMembers,
        method: IsometrikHttpMethod.put,
      ),
      body: IsometrikAddMeetingMembersRequest(
        meetingId: meetingId,
        members: memberIds,
      ).toJson(),
      decode: IsometrikMeetingAck.fromJson,
    );
    return r.when(
      success: (_) => const IsometrikSuccess<Null>(null),
      failure: IsometrikFailure.new,
    );
  }

  Future<IsometrikResult<Null>> publishMessage({
    required String meetingId,
    required String deviceId,
    required String messageBody,
  }) async {
    final body = IsometrikPublishMessageRequest(
      deviceId: deviceId,
      meetingId: meetingId,
      body: messageBody,
    );
    final r = await _client.sendJson<IsometrikMeetingAck>(
      const IsometrikEndpoint(
        path: IsometrikApiPaths.publishMessage,
        method: IsometrikHttpMethod.post,
      ),
      body: body.toJson(),
      decode: IsometrikMeetingAck.fromJson,
    );
    return r.when(
      success: (_) => const IsometrikSuccess<Null>(null),
      failure: IsometrikFailure.new,
    );
  }

  Future<IsometrikResult<Null>> updatePushRegistryApnsToken({
    required bool addApnsDeviceToken,
    required String apnsDeviceToken,
  }) async {
    final body = IsometrikUpdateUserRequest(
      addApnsDeviceToken: addApnsDeviceToken,
      apnsDeviceToken: apnsDeviceToken,
    );
    final r = await _client.sendJson<IsometrikUpdateUserAck>(
      const IsometrikEndpoint(
        path: IsometrikApiPaths.updateUser,
        method: IsometrikHttpMethod.patch,
      ),
      body: body.toJson(),
      decode: IsometrikUpdateUserAck.fromJson,
    );
    return r.when(
      success: (_) => const IsometrikSuccess<Null>(null),
      failure: IsometrikFailure.new,
    );
  }
}
