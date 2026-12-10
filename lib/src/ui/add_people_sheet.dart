part of 'isometrik_call_page.dart';

/// "Add people" sheet: search eligible users, pick several, add them to the
/// call. Resolves to `true` when people were added.
Future<bool> _showAddPeopleSheet({
  required BuildContext context,
  required IsometrikCallController ctrl,
  required IsometrikCallPageConfig cfg,
}) async {
  final added = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    barrierColor: Colors.black38,
    builder: (BuildContext sheetContext) => IsometrikCallThemeScope.wrap(
      theme: cfg.resolvedTheme,
      strings: cfg.resolvedStrings,
      child: FractionallySizedBox(
        heightFactor: 0.92,
        child: _AddPeopleSheet(ctrl: ctrl, cfg: cfg),
      ),
    ),
  );
  return added ?? false;
}

class _AddPeopleSheet extends StatefulWidget {
  const _AddPeopleSheet({required this.ctrl, required this.cfg});

  final IsometrikCallController ctrl;
  final IsometrikCallPageConfig cfg;

  @override
  State<_AddPeopleSheet> createState() => _AddPeopleSheetState();
}

class _AddPeopleSheetState extends State<_AddPeopleSheet> {
  static const int _pageSize = 20;

  final TextEditingController _search = TextEditingController();
  final ScrollController _scroll = ScrollController();
  final List<IsometrikEligibleMember> _people = <IsometrikEligibleMember>[];
  final Map<String, IsometrikEligibleMember> _selected =
      <String, IsometrikEligibleMember>{};

  Timer? _debounce;
  bool _loading = false;
  bool _hasMore = true;
  bool _adding = false;
  String? _error;

  /// Bumped on every new search so late pages from an old query are dropped.
  int _queryGeneration = 0;

  IsometrikCallController get _ctrl => widget.ctrl;
  IsometrikCallStrings get _str => widget.cfg.resolvedStrings;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    unawaited(_load(reset: true));
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    if (_scroll.position.extentAfter < 300) unawaited(_load());
  }

  void _onSearchChanged(String _) {
    _debounce?.cancel();
    _debounce = Timer(
      const Duration(milliseconds: 350),
      () => unawaited(_load(reset: true)),
    );
  }

  /// Already in the call or yourself — never offered.
  Set<String> get _excludedIds => <String>{
    if ((_ctrl.localUserId ?? '').isNotEmpty) _ctrl.localUserId!,
    for (final m in _ctrl.meetingMembers) m.userId,
    for (final m in _ctrl.members)
      if ((m.memberId ?? '').isNotEmpty) m.memberId!,
  };

  Future<void> _load({bool reset = false}) async {
    if (reset) {
      _queryGeneration++;
      _hasMore = true;
    } else if (_loading || !_hasMore) {
      return;
    }
    final generation = _queryGeneration;
    final skip = reset ? 0 : _people.length;
    setState(() {
      _loading = true;
      _error = null;
      if (reset) _people.clear();
    });

    final r = await _ctrl.fetchEligibleMembers(
      searchTag: _search.text,
      skip: skip,
      limit: _pageSize,
    );
    if (!mounted || generation != _queryGeneration) return;
    setState(() {
      _loading = false;
      switch (r) {
        case IsometrikSuccess(:final data):
          final excluded = _excludedIds;
          final have = <String>{for (final p in _people) p.userId};
          _people.addAll(
            data.where(
              (p) =>
                  p.userId.isNotEmpty &&
                  !excluded.contains(p.userId) &&
                  !have.contains(p.userId),
            ),
          );
          _hasMore = data.length >= _pageSize;
        case IsometrikFailure(:final error):
          _hasMore = false;
          IsometrikLog.w('AddPeople', 'load failed', error);
          _error = _str.loadPeopleFailed;
      }
    });
  }

  void _toggle(IsometrikEligibleMember person) {
    setState(() {
      if (_selected.remove(person.userId) == null) {
        _selected[person.userId] = person;
      }
    });
  }

  Future<void> _add() async {
    if (_selected.isEmpty || _adding) return;
    setState(() {
      _adding = true;
      _error = null;
    });
    final r = await _ctrl.addMembers(_selected.values.toList());
    if (!mounted) return;
    switch (r) {
      case IsometrikSuccess():
        Navigator.of(context).pop(true);
      case IsometrikFailure(:final error):
        setState(() {
          _adding = false;
          IsometrikLog.w('AddPeople', 'add failed', error);
          _error = _str.addPeopleFailed;
        });
    }
  }

  String _nameOf(IsometrikEligibleMember p) {
    final name = p.userName.trim();
    return name.isNotEmpty ? name : p.userIdentifier;
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: context._callTheme.sheetColor,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
      ),
      child: Column(
        children: <Widget>[
          const _SheetHandle(),
          _buildHeader(),
          _buildSearchField(),
          if (_selected.isNotEmpty) _buildSelectedStrip(),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
              child: Text(
                _error!,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: context._callTheme.dangerColor,
                  fontSize: 13,
                ),
              ),
            ),
          Expanded(child: _buildList(bottomInset)),
        ],
      ),
    );
  }

  Widget _buildHeader() {
    final canAdd = _selected.isNotEmpty && !_adding;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
      child: Row(
        children: <Widget>[
          TextButton(
            onPressed: _adding ? null : () => Navigator.of(context).pop(false),
            style: TextButton.styleFrom(
              foregroundColor: context._callTheme.onSurfaceColor,
            ),
            child: Text(_str.cancel, style: const TextStyle(fontSize: 16)),
          ),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  _str.addPeople,
                  style: context._callTheme.resolvedTitleStyle.copyWith(
                    fontSize: 17,
                  ),
                ),
                if (_selected.isNotEmpty)
                  Text(
                    _str.selectedCount(_selected.length),
                    style: TextStyle(
                      color: context._callTheme.mutedTextColor,
                      fontSize: 12,
                    ),
                  ),
              ],
            ),
          ),
          SizedBox(
            width: 72,
            child: _adding
                ? Center(
                    child: SizedBox.square(
                      dimension: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: context._callTheme.accentColor,
                      ),
                    ),
                  )
                : TextButton(
                    onPressed: canAdd ? _add : null,
                    style: TextButton.styleFrom(
                      foregroundColor: context._callTheme.accentColor,
                      disabledForegroundColor: Colors.white30,
                    ),
                    child: Text(
                      _str.add,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchField() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
      child: TextField(
        controller: _search,
        onChanged: _onSearchChanged,
        textInputAction: TextInputAction.search,
        style: const TextStyle(color: Colors.white, fontSize: 16),
        cursorColor: context._callTheme.accentColor,
        decoration: InputDecoration(
          hintText: _str.searchPeopleHint,
          hintStyle: TextStyle(color: context._callTheme.mutedTextColor),
          prefixIcon: Icon(
            Icons.search_rounded,
            color: context._callTheme.mutedTextColor,
          ),
          filled: true,
          fillColor: context._callTheme.sheetRowColor,
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(vertical: 12),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(24),
            borderSide: BorderSide.none,
          ),
        ),
      ),
    );
  }

  Widget _buildSelectedStrip() {
    final selected = _selected.values.toList();
    return SizedBox(
      height: 92,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        itemCount: selected.length,
        separatorBuilder: (_, _) => const SizedBox(width: 14),
        itemBuilder: (BuildContext context, int i) {
          final p = selected[i];
          return GestureDetector(
            onTap: () => _toggle(p),
            child: SizedBox(
              width: 60,
              child: Column(
                children: <Widget>[
                  Stack(
                    clipBehavior: Clip.none,
                    children: <Widget>[
                      _ProfileAvatar(
                        name: _nameOf(p),
                        imageUrl: _resolvedImage(
                          widget.cfg,
                          p.userProfileImageUrl,
                        ),
                        size: 52,
                      ),
                      Positioned(
                        right: -2,
                        bottom: -2,
                        child: Container(
                          decoration: BoxDecoration(
                            color: const Color(0xFF3A3F41),
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: context._callTheme.sheetColor,
                              width: 2,
                            ),
                          ),
                          padding: const EdgeInsets.all(2),
                          child: const Icon(
                            Icons.close_rounded,
                            size: 14,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    _nameOf(p),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: context._callTheme.mutedTextColor,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildList(double bottomInset) {
    if (_people.isEmpty) {
      return Center(
        child: _loading
            ? SizedBox.square(
                dimension: 24,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: context._callTheme.mutedTextColor,
                ),
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    _search.text.trim().isEmpty
                        ? _str.noOneToAdd
                        : _str.noSearchResults(_search.text.trim()),
                    style: TextStyle(
                      color: context._callTheme.mutedTextColor,
                      fontSize: 15,
                    ),
                  ),
                  if (_error != null)
                    TextButton(
                      onPressed: () => unawaited(_load(reset: true)),
                      style: TextButton.styleFrom(
                        foregroundColor: context._callTheme.accentColor,
                      ),
                      child: Text(_str.retry),
                    ),
                ],
              ),
      );
    }
    return ListView.builder(
      controller: _scroll,
      padding: EdgeInsets.fromLTRB(16, 4, 16, bottomInset + 24),
      itemCount: _people.length + (_loading ? 1 : 0),
      itemBuilder: (BuildContext context, int i) {
        if (i >= _people.length) {
          return Padding(
            padding: EdgeInsets.all(16),
            child: Center(
              child: SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: context._callTheme.mutedTextColor,
                ),
              ),
            ),
          );
        }
        final p = _people[i];
        final isSelected = _selected.containsKey(p.userId);
        return _SheetRow(
          leading: _ProfileAvatar(
            name: _nameOf(p),
            imageUrl: _resolvedImage(widget.cfg, p.userProfileImageUrl),
            size: 44,
          ),
          title: _nameOf(p),
          trailing: _SelectCircle(selected: isSelected),
          onTap: _adding ? null : () => _toggle(p),
        );
      },
    );
  }
}

class _SelectCircle extends StatelessWidget {
  const _SelectCircle({required this.selected});

  final bool selected;

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 150),
      width: 24,
      height: 24,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: selected ? context._callTheme.accentColor : Colors.transparent,
        border: Border.all(
          color: selected
              ? context._callTheme.accentColor
              : context._callTheme.mutedTextColor,
          width: 2,
        ),
      ),
      child: selected
          ? const Icon(Icons.check_rounded, size: 16, color: Colors.black)
          : null,
    );
  }
}
