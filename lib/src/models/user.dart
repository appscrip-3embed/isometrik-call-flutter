import 'json_parsing.dart';

/// Search / directory user — mirrors `ISMCallUser`.
class IsometrikDirectoryUser {
  const IsometrikDirectoryUser({
    required this.userProfileImageUrl,
    required this.userName,
    required this.userIdentifier,
    required this.userId,
    required this.updatedAt,
    required this.notification,
    required this.createdAt,
  });

  /// Accepts the user itself or a `{user: {...}}` / `{data: {...}}` wrapper
  /// (same as the web SDK).
  factory IsometrikDirectoryUser.fromJson(Map<String, dynamic> json) {
    final src = jsonObject(json, 'user') ?? jsonObject(json, 'data') ?? json;
    return IsometrikDirectoryUser(
      userProfileImageUrl: jsonString(src['userProfileImageUrl']) ?? '',
      userName: jsonString(src['userName']) ?? '',
      userIdentifier: jsonString(src['userIdentifier']) ?? '',
      userId: jsonString(src['userId']) ?? '',
      updatedAt: jsonInt(src['updatedAt']) ?? 0,
      notification: jsonBool(src['notification']) ?? false,
      createdAt: jsonInt(src['createdAt']) ?? 0,
    );
  }

  final String userProfileImageUrl;
  final String userName;
  final String userIdentifier;
  final String userId;
  final int updatedAt;
  final bool notification;
  final int createdAt;
}

class IsometrikDirectoryUsers {
  const IsometrikDirectoryUsers({required this.users, required this.msg});

  factory IsometrikDirectoryUsers.fromJson(Map<String, dynamic> json) {
    final raw = json['users'];
    final list = raw is List ? raw : const <Object?>[];
    return IsometrikDirectoryUsers(
      users: list
          .whereType<Map>()
          .map(
            (e) => IsometrikDirectoryUser.fromJson(
              e.map((k, v) => MapEntry(k.toString(), v)),
            ),
          )
          .toList(),
      msg: jsonString(json['msg']) ?? '',
    );
  }

  final List<IsometrikDirectoryUser> users;
  final String msg;
}

/// Meeting member — mirrors `ISMCallMember`.
class IsometrikCallMember {
  IsometrikCallMember({
    this.memberName,
    this.memberIdentifier,
    this.memberId,
    this.isPublishing,
    this.isAdmin,
    this.memberProfileImageUrl,
  });

  final String? memberName;
  final String? memberIdentifier;
  final String? memberId;
  final bool? isPublishing;
  final bool? isAdmin;
  final String? memberProfileImageUrl;

  factory IsometrikCallMember.fromJson(Map<String, dynamic> json) {
    return IsometrikCallMember(
      memberName: jsonString(json['memberName']),
      memberIdentifier: jsonString(json['memberIdentifier']),
      memberId: jsonString(json['memberId']),
      isPublishing: jsonBool(json['isPublishing']),
      isAdmin: jsonBool(json['isAdmin']),
      memberProfileImageUrl: jsonString(json['memberProfileImageUrl']),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    if (memberName != null) 'memberName': memberName,
    if (memberIdentifier != null) 'memberIdentifier': memberIdentifier,
    if (memberId != null) 'memberId': memberId,
    if (isPublishing != null) 'isPublishing': isPublishing,
    if (isAdmin != null) 'isAdmin': isAdmin,
    if (memberProfileImageUrl != null)
      'memberProfileImageUrl': memberProfileImageUrl,
  };
}

/// `GET /chat/user/presignedurl/create`: where to PUT the image
/// ([presignedUrl]) and its public address once uploaded ([mediaUrl]).
class IsometrikPresignedUpload {
  const IsometrikPresignedUpload({
    required this.presignedUrl,
    required this.mediaUrl,
  });

  factory IsometrikPresignedUpload.fromJson(Map<String, dynamic> json) {
    return IsometrikPresignedUpload(
      presignedUrl: jsonString(json['presignedUrl']) ?? '',
      mediaUrl: jsonString(json['mediaUrl']) ?? '',
    );
  }

  final String presignedUrl;
  final String mediaUrl;
}

/// Auth response — mirrors `ISMCallAuth`.
class IsometrikAuthSession {
  const IsometrikAuthSession({
    required this.userToken,
    required this.userId,
    required this.msg,
  });

  factory IsometrikAuthSession.fromJson(Map<String, dynamic> json) {
    return IsometrikAuthSession(
      userToken: jsonString(json['userToken']) ?? '',
      userId: jsonString(json['userId']) ?? '',
      msg: jsonString(json['msg']) ?? '',
    );
  }

  final String userToken;
  final String userId;
  final String msg;
}

/// PATCH user ack — mirrors `ISMUpdateUser`.
class IsometrikUpdateUserAck {
  const IsometrikUpdateUserAck({this.msg});

  factory IsometrikUpdateUserAck.fromJson(Map<String, dynamic> json) {
    return IsometrikUpdateUserAck(msg: json['msg'] as String?);
  }

  final String? msg;
}
