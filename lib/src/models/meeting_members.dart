int? _asInt(Object? v) => switch (v) {
  int() => v,
  num() => v.toInt(),
  String() => int.tryParse(v),
  _ => null,
};

bool _asBool(Object? v) => switch (v) {
  bool() => v,
  num() => v != 0,
  String() => v.toLowerCase() == 'true' || v == '1',
  _ => false,
};

String _asString(Object? v) => v is String ? v : (v?.toString() ?? '');

Map<String, dynamic> _asMap(Object? v) =>
    v is Map ? Map<String, dynamic>.from(v) : const <String, dynamic>{};

/// One entry of `GET /meetings/v1/members`.
class IsometrikMeetingMemberDetail {
  const IsometrikMeetingMemberDetail({
    required this.userId,
    this.userName = '',
    this.userIdentifier = '',
    this.userProfileImageUrl = '',
    this.online = false,
    this.lastSeen,
    this.joinTime,
    this.leaveTime,
    this.isPublishing = false,
    this.isHost = false,
    this.isAdmin = false,
    this.deviceId,
    this.accepted = false,
    this.metaData = const <String, dynamic>{},
  });

  factory IsometrikMeetingMemberDetail.fromJson(Map<String, dynamic> json) {
    final deviceId = _asString(json['deviceId']).trim();
    return IsometrikMeetingMemberDetail(
      userId: _asString(json['userId']),
      userName: _asString(json['userName']),
      userIdentifier: _asString(json['userIdentifier']),
      userProfileImageUrl: _asString(json['userProfileImageUrl']),
      online: _asBool(json['online']),
      lastSeen: _asInt(json['lastSeen']),
      joinTime: _asInt(json['joinTime']),
      leaveTime: _asInt(json['leaveTime']),
      isPublishing: _asBool(json['isPublishing']),
      isHost: _asBool(json['isHost']),
      isAdmin: _asBool(json['isAdmin']),
      deviceId: deviceId.isEmpty ? null : deviceId,
      accepted: _asBool(json['accepted']),
      metaData: _asMap(json['metaData']),
    );
  }

  final String userId;
  final String userName;
  final String userIdentifier;
  final String userProfileImageUrl;
  final bool online;
  final int? lastSeen;
  final int? joinTime;
  final int? leaveTime;
  final bool isPublishing;
  final bool isHost;
  final bool isAdmin;
  final String? deviceId;
  final bool accepted;
  final Map<String, dynamic> metaData;

  /// Joined at some point and left afterwards.
  bool get hasLeft {
    final join = joinTime ?? 0;
    final leave = leaveTime ?? 0;
    return join > 0 && leave > join;
  }
}

/// `GET /meetings/v1/members` response.
class IsometrikMeetingMembersList {
  const IsometrikMeetingMembersList({
    this.membersCount = 0,
    this.members = const <IsometrikMeetingMemberDetail>[],
  });

  factory IsometrikMeetingMembersList.fromJson(Map<String, dynamic> json) {
    final raw = json['meetingMembers'];
    final members = raw is List
        ? <IsometrikMeetingMemberDetail>[
            for (final e in raw)
              if (e is Map)
                IsometrikMeetingMemberDetail.fromJson(
                  Map<String, dynamic>.from(e),
                ),
          ]
        : const <IsometrikMeetingMemberDetail>[];
    return IsometrikMeetingMembersList(
      membersCount: _asInt(json['membersCount']) ?? members.length,
      members: members,
    );
  }

  final int membersCount;
  final List<IsometrikMeetingMemberDetail> members;
}

/// One entry of `GET /meetings/v1/eligible/members`.
class IsometrikEligibleMember {
  const IsometrikEligibleMember({
    required this.userId,
    this.userName = '',
    this.userIdentifier = '',
    this.userProfileImageUrl = '',
    this.online = false,
    this.lastSeen,
    this.metaData = const <String, dynamic>{},
  });

  factory IsometrikEligibleMember.fromJson(Map<String, dynamic> json) {
    return IsometrikEligibleMember(
      userId: _asString(json['userId']),
      userName: _asString(json['userName']),
      userIdentifier: _asString(json['userIdentifier']),
      userProfileImageUrl: _asString(json['userProfileImageUrl']),
      online: _asBool(json['online']),
      lastSeen: _asInt(json['lastSeen']),
      metaData: _asMap(json['metaData']),
    );
  }

  final String userId;
  final String userName;
  final String userIdentifier;
  final String userProfileImageUrl;
  final bool online;
  final int? lastSeen;
  final Map<String, dynamic> metaData;
}

/// `GET /meetings/v1/eligible/members` response.
class IsometrikEligibleMembersList {
  const IsometrikEligibleMembersList({
    this.members = const <IsometrikEligibleMember>[],
  });

  factory IsometrikEligibleMembersList.fromJson(Map<String, dynamic> json) {
    final raw = json['meetingEligibleMembers'];
    return IsometrikEligibleMembersList(
      members: raw is List
          ? <IsometrikEligibleMember>[
              for (final e in raw)
                if (e is Map)
                  IsometrikEligibleMember.fromJson(
                    Map<String, dynamic>.from(e),
                  ),
            ]
          : const <IsometrikEligibleMember>[],
    );
  }

  final List<IsometrikEligibleMember> members;
}
