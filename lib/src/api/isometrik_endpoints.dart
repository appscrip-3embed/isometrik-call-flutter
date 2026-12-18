/// Base URLs and routes — mirrors Swift `ISMCallMeetingEndpoints` + `ISMCallAuthEndpoints`.
class IsometrikApiPaths {
  IsometrikApiPaths._();

  static const String defaultBaseUrl = 'https://apis.isometrik.io';

  // Meetings
  static const String meetingsList = '/meetings/v1/meetings';
  static const String createMeeting = '/meetings/v1/meeting';

  // v2 "public" meetings (group calls; same as the web SDK).
  static const String createPublicMeeting = '/meetings/v2/meeting';
  static const String joinPublicMeeting = '/meetings/v2/join';
  static const String startPublicPublishing = '/meetings/v2/publish/start';
  static const String stopPublicPublishing = '/meetings/v2/publish/stop';
  static const String leavePublicMeeting = '/meetings/v2/leave';
  static const String acceptMeeting = '/meetings/v1/accept';
  static const String rejectMeeting = '/meetings/v1/reject';
  static const String startPublishing = '/meetings/v1/publish/start';

  /// Stop publishing but stay a member (rejoin later).
  static const String stopPublishing = '/meetings/v1/publish/stop';
  static const String publishMessage = '/meetings/v1/publish/message';
  static const String updateUser = '/chat/user';

  /// POST: create a user (same path as [updateUser]).
  static const String createUser = '/chat/user';

  /// GET: presigned URL for a profile image upload.
  static const String createUserPresignedUrl = '/chat/user/presignedurl/create';
  static const String leaveMeetingPath = '/meetings/v1/leave';

  /// GET: members of a meeting. PUT: add members to a meeting.
  static const String meetingMembers = '/meetings/v1/members';

  /// GET: users who can be added to a meeting.
  static const String eligibleMeetingMembers = '/meetings/v1/eligible/members';

  // Auth
  static const String authenticate = '/streaming/v2/user/authenticate';
  static const String users = '/streaming/v2/users';
}

enum IsometrikHttpMethod { get, post, put, delete, patch }

/// Describes one HTTP call (Swift `ISMURLConvertible` equivalent).
class IsometrikEndpoint {
  const IsometrikEndpoint({
    required this.path,
    required this.method,
    this.query = const <String, String>{},
  });

  final String path;
  final IsometrikHttpMethod method;
  final Map<String, String> query;

  Uri resolveUri(String baseUrl) {
    final base = baseUrl.endsWith('/')
        ? baseUrl.substring(0, baseUrl.length - 1)
        : baseUrl;
    final uri = Uri.parse('$base$path');
    if (query.isEmpty) {
      return uri;
    }
    return uri.replace(queryParameters: {...uri.queryParameters, ...query});
  }
}
