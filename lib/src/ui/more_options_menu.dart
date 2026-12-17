part of 'isometrik_call_page.dart';

// Frosted popups that open just above a control-bar button: the audio output
// picker and the More (⋯) menu.

/// Shows [builder]'s popup above the button with [anchorKey] and returns the
/// value it pops with (null when dismissed).
Future<T?> _showCallPopup<T>({
  required BuildContext context,
  required GlobalKey anchorKey,
  required String barrierLabel,
  required IsometrikCallTheme theme,
  required IsometrikCallStrings strings,
  required Widget Function(Rect? anchor) builder,
}) {
  final anchorBox = anchorKey.currentContext?.findRenderObject() as RenderBox?;
  final overlayBox =
      Navigator.of(context).overlay?.context.findRenderObject() as RenderBox?;
  Rect? anchor;
  if (anchorBox != null && overlayBox != null && anchorBox.hasSize) {
    final topLeft = anchorBox.localToGlobal(Offset.zero, ancestor: overlayBox);
    anchor = topLeft & anchorBox.size;
  }

  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: barrierLabel,
    barrierColor: Colors.transparent,
    transitionDuration: const Duration(milliseconds: 160),
    pageBuilder: (BuildContext dialogContext, _, _) =>
        IsometrikCallThemeScope.wrap(
          theme: theme,
          strings: strings,
          child: builder(anchor),
        ),
    transitionBuilder: (_, Animation<double> animation, _, Widget child) {
      final curved = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
      );
      return FadeTransition(
        opacity: curved,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.92, end: 1).animate(curved),
          alignment: Alignment.bottomCenter,
          child: child,
        ),
      );
    },
  );
}

/// Frosted panel of [children] rows, centered above [anchor] (overlay
/// coordinates; null → centered above the control bar).
class _CallPopupPanel extends StatelessWidget {
  const _CallPopupPanel({required this.anchor, required this.children});

  final Rect? anchor;
  final List<Widget> children;

  static const double width = 260;
  static const double rowHeight = 52;

  @override
  Widget build(BuildContext context) {
    final theme = IsometrikCallThemeScope.of(context);
    final screen = MediaQuery.sizeOf(context);
    final padding = MediaQuery.paddingOf(context);
    final a =
        anchor ??
        Rect.fromCenter(
          center: Offset(screen.width / 2, screen.height - padding.bottom - 60),
          width: theme.controlButtonSize,
          height: theme.controlButtonSize,
        );
    final left = (a.center.dx - width / 2)
        .clamp(12.0, math.max(12.0, screen.width - width - 12))
        .toDouble();
    // Sit just above the button, overlapping the bar like WhatsApp.
    final bottom = screen.height - a.top + 6;

    return Stack(
      children: <Widget>[
        Positioned(
          left: left,
          bottom: bottom,
          width: width,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(22),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 30, sigmaY: 30),
              child: Material(
                color: theme.surfaceColor.withValues(alpha: 0.88),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: children,
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// One entry of the More (⋯) menu.
class _MoreMenuItem {
  const _MoreMenuItem({
    required this.icon,
    required this.label,
    required this.onSelected,
    this.isActive = false,
    this.isDisabled = false,
  });

  final IconData icon;
  final String label;

  /// Runs after the menu has closed.
  final VoidCallback onSelected;

  /// Highlighted (e.g. "Resume call" while on hold).
  final bool isActive;
  final bool isDisabled;
}

/// Opens the More (⋯) menu above [anchorKey] and runs the picked item.
Future<void> _showMoreOptionsMenu({
  required BuildContext context,
  required GlobalKey anchorKey,
  required List<_MoreMenuItem> items,
  required IsometrikCallTheme theme,
  required IsometrikCallStrings strings,
}) async {
  if (items.isEmpty) return;
  final picked = await _showCallPopup<_MoreMenuItem>(
    context: context,
    anchorKey: anchorKey,
    barrierLabel: strings.moreOptions,
    theme: theme,
    strings: strings,
    builder: (Rect? anchor) => _MoreOptionsMenu(anchor: anchor, items: items),
  );
  picked?.onSelected();
}

class _MoreOptionsMenu extends StatelessWidget {
  const _MoreOptionsMenu({required this.anchor, required this.items});

  final Rect? anchor;
  final List<_MoreMenuItem> items;

  @override
  Widget build(BuildContext context) {
    return _CallPopupPanel(
      anchor: anchor,
      children: <Widget>[for (final item in items) _row(context, item)],
    );
  }

  Widget _row(BuildContext context, _MoreMenuItem item) {
    final theme = IsometrikCallThemeScope.of(context);
    final color = item.isActive ? theme.accentColor : theme.onSurfaceColor;
    return Semantics(
      button: true,
      enabled: !item.isDisabled,
      child: Opacity(
        opacity: item.isDisabled ? 0.4 : 1,
        child: InkWell(
          onTap: item.isDisabled ? null : () => Navigator.of(context).pop(item),
          child: SizedBox(
            height: _CallPopupPanel.rowHeight,
            child: Row(
              children: <Widget>[
                const SizedBox(width: 20),
                Icon(item.icon, color: color, size: 24),
                const SizedBox(width: 16),
                Expanded(
                  child: Text(
                    item.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.resolvedBodyStyle.copyWith(
                      fontSize: 17,
                      color: color,
                    ),
                  ),
                ),
                const SizedBox(width: 16),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
