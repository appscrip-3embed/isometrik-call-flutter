part of 'isometrik_call_page.dart';

// Sheets for "who's on this call" and "Add people", colored by
// [IsometrikCallTheme] (`sheetColor`, `sheetRowColor`, `accentColor`).

extension on BuildContext {
  IsometrikCallTheme get _callTheme => IsometrikCallThemeScope.of(this);
  IsometrikCallStrings get _callStrings =>
      IsometrikCallThemeScope.stringsOf(this);
}

/// True when [member] is the LiveKit participant [participant].
bool _memberMatchesParticipant(
  IsometrikMeetingMemberDetail member,
  RemoteParticipant participant,
) {
  final ids = _identityCandidates(participant.identity);
  final uid = member.userId.trim();
  final ident = member.userIdentifier.trim();
  return (uid.isNotEmpty && ids.contains(uid)) ||
      (ident.isNotEmpty && ids.contains(ident));
}

String _memberDisplayName(
  IsometrikMeetingMemberDetail m, [
  String unknown = 'Unknown',
]) {
  final name = m.userName.trim();
  if (name.isNotEmpty) return name;
  final ident = m.userIdentifier.trim();
  return ident.isNotEmpty ? ident : unknown;
}

String? _resolvedImage(IsometrikCallPageConfig cfg, String raw) {
  final value = raw.trim();
  if (value.isEmpty) return null;
  final convert = cfg.resolveImageUrl;
  final resolved = (convert == null ? value : convert(value))?.trim() ?? '';
  return resolved.isEmpty ? null : resolved;
}

/// "Connected / Not connected" sheet opened from the group icon.
Future<void> _showParticipantsSheet({
  required BuildContext context,
  required IsometrikCallController ctrl,
  required IsometrikCallPageConfig cfg,
}) {
  unawaited(ctrl.fetchMeetingMembers());
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    barrierColor: Colors.black26,
    builder: (BuildContext sheetContext) => IsometrikCallThemeScope.wrap(
      theme: cfg.resolvedTheme,
      strings: cfg.resolvedStrings,
      child: DraggableScrollableSheet(
        initialChildSize: 0.6,
        minChildSize: 0.35,
        maxChildSize: 0.92,
        expand: false,
        builder: (BuildContext context, ScrollController scrollController) =>
            _ParticipantsSheet(
              ctrl: ctrl,
              cfg: cfg,
              scrollController: scrollController,
            ),
      ),
    ),
  );
}

class _ParticipantsSheet extends StatelessWidget {
  const _ParticipantsSheet({
    required this.ctrl,
    required this.cfg,
    required this.scrollController,
  });

  final IsometrikCallController ctrl;
  final IsometrikCallPageConfig cfg;
  final ScrollController scrollController;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: ctrl.stateChanges,
      builder: (BuildContext context, _) {
        final remotes =
            ctrl.liveKit.currentRoom?.remoteParticipants.values.toList() ??
            <RemoteParticipant>[];
        final selfId = ctrl.localUserId?.trim() ?? '';
        final notConnected = <IsometrikMeetingMemberDetail>[
          for (final m in ctrl.meetingMembers)
            if (m.userId != selfId &&
                !remotes.any((p) => _memberMatchesParticipant(m, p)))
              m,
        ];

        return DecoratedBox(
          decoration: BoxDecoration(
            color: context._callTheme.sheetColor,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
          ),
          child: ListView(
            controller: scrollController,
            padding: EdgeInsets.fromLTRB(
              16,
              0,
              16,
              MediaQuery.paddingOf(context).bottom + 24,
            ),
            children: <Widget>[
              const _SheetHandle(),
              Padding(
                padding: const EdgeInsets.only(top: 14, bottom: 18),
                child: Text(
                  context._callStrings.connectedCount(remotes.length),
                  textAlign: TextAlign.center,
                  style: context._callTheme.resolvedTitleStyle.copyWith(
                    fontSize: 18,
                  ),
                ),
              ),
              if (cfg.allowAddParticipants &&
                  ctrl.status != IsometrikCallStatus.ended)
                _SheetRow(
                  leading: Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: context._callTheme.accentColor.withValues(
                        alpha: 0.18,
                      ),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      Icons.add_rounded,
                      color: context._callTheme.accentColor,
                      size: 28,
                    ),
                  ),
                  title: context._callStrings.addPeople,
                  onTap: () => _showAddPeopleSheet(
                    context: context,
                    ctrl: ctrl,
                    cfg: cfg,
                  ),
                ),
              if (remotes.isNotEmpty) ...<Widget>[
                _SheetSectionTitle(context._callStrings.connectedSection),
                for (var i = 0; i < remotes.length; i++)
                  Builder(
                    builder: (BuildContext context) {
                      final profile = _resolveRemoteParticipant(
                        remotes[i],
                        ctrl: ctrl,
                        cfg: cfg,
                        fallbackIndex: i + 1,
                      );
                      return _SheetRow(
                        leading: _ProfileAvatar(
                          name: profile.name,
                          imageUrl: profile.imageUrl,
                          size: 44,
                        ),
                        title: profile.name,
                        trailing: remotes[i].isMuted
                            ? Icon(
                                Icons.mic_off_rounded,
                                color: context._callTheme.mutedTextColor,
                                size: 20,
                              )
                            : null,
                      );
                    },
                  ),
              ],
              if (notConnected.isNotEmpty) ...<Widget>[
                _SheetSectionTitle(context._callStrings.notConnectedSection),
                for (final m in notConnected)
                  _SheetRow(
                    leading: _ProfileAvatar(
                      name: _memberDisplayName(
                        m,
                        context._callStrings.unknownParticipant,
                      ),
                      imageUrl: _resolvedImage(cfg, m.userProfileImageUrl),
                      size: 44,
                    ),
                    title: _memberDisplayName(
                      m,
                      context._callStrings.unknownParticipant,
                    ),
                    trailing: m.hasLeft
                        ? Text(
                            context._callStrings.leftCall,
                            style: TextStyle(
                              color: context._callTheme.mutedTextColor,
                              fontSize: 14,
                            ),
                          )
                        : const _RingingDots(),
                  ),
              ],
              if (ctrl.isLoadingMembers)
                Padding(
                  padding: const EdgeInsets.only(top: 24),
                  child: Center(
                    child: SizedBox.square(
                      dimension: 22,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: context._callTheme.mutedTextColor,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _SheetHandle extends StatelessWidget {
  const _SheetHandle();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Container(
        margin: const EdgeInsets.only(top: 10),
        width: 40,
        height: 5,
        decoration: BoxDecoration(
          color: Colors.white24,
          borderRadius: BorderRadius.circular(3),
        ),
      ),
    );
  }
}

class _SheetSectionTitle extends StatelessWidget {
  const _SheetSectionTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 22, 4, 10),
      child: Text(
        text,
        style: TextStyle(
          color: context._callTheme.mutedTextColor,
          fontSize: 15,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}

class _SheetRow extends StatelessWidget {
  const _SheetRow({
    required this.leading,
    required this.title,
    this.trailing,
    this.onTap,
  });

  final Widget leading;
  final String title;
  final Widget? trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: context._callTheme.sheetRowColor,
        borderRadius: BorderRadius.circular(30),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: Row(
              children: <Widget>[
                leading,
                const SizedBox(width: 14),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white, fontSize: 17),
                  ),
                ),
                if (trailing != null) ...<Widget>[
                  const SizedBox(width: 10),
                  trailing!,
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// "• • •" pulse shown while an invited member is still being rung.
class _RingingDots extends StatefulWidget {
  const _RingingDots();

  @override
  State<_RingingDots> createState() => _RingingDotsState();
}

class _RingingDotsState extends State<_RingingDots>
    with SingleTickerProviderStateMixin {
  late final AnimationController _anim = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  )..repeat();

  @override
  void dispose() {
    _anim.dispose();
    super.dispose();
  }

  /// Each dot lights up in turn, then fades.
  double _dotAlpha(int index) {
    final phase = (_anim.value - index / 3) % 1.0;
    return phase < 0.4 ? 1 - phase / 0.4 * 0.7 : 0.3;
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _anim,
      builder: (BuildContext context, _) => Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (var i = 0; i < 3; i++)
            Container(
              margin: const EdgeInsets.symmetric(horizontal: 2.5),
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: context._callTheme.mutedTextColor.withValues(
                  alpha: _dotAlpha(i),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
