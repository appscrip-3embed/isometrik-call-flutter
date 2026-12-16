part of 'isometrik_call_page.dart';

// Bottom control bar: one frosted pill, round buttons. Colors come from
// [IsometrikCallTheme]: active buttons use `controlActiveColor`, inactive
// `controlColor`, end call `dangerColor`.

class _CallControlBar extends StatelessWidget {
  const _CallControlBar({required this.items});

  final List<_CallControlItem> items;

  @override
  Widget build(BuildContext context) {
    final theme = IsometrikCallThemeScope.of(context);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(44),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
              decoration: BoxDecoration(
                color: theme.controlBarColor,
                borderRadius: BorderRadius.circular(44),
              ),
              child: Row(
                children: <Widget>[
                  for (final item in items)
                    Expanded(
                      child: Center(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: _ControlIconButton(item: item),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CallControlItem {
  const _CallControlItem({
    required this.icon,
    this.onTap,
    this.isActive = false,
    this.isDanger = false,
    this.isDisabled = false,
    this.buttonKey,
    this.semanticLabel,
  });

  final IconData icon;
  final VoidCallback? onTap;
  final bool isActive;
  final bool isDanger;
  final bool isDisabled;

  /// Lets a popup (audio route menu) anchor itself above this button.
  final GlobalKey? buttonKey;
  final String? semanticLabel;
}

class _ControlIconButton extends StatelessWidget {
  const _ControlIconButton({required this.item});

  final _CallControlItem item;

  @override
  Widget build(BuildContext context) {
    final theme = IsometrikCallThemeScope.of(context);
    final bgColor = item.isDanger
        ? theme.dangerColor
        : item.isActive
        ? theme.controlActiveColor
        : theme.controlColor;
    final iconColor = item.isDanger
        ? Colors.white
        : item.isActive
        ? theme.controlActiveIconColor
        : theme.controlIconColor;

    return Semantics(
      button: true,
      enabled: !item.isDisabled,
      toggled: item.isDanger ? null : item.isActive,
      label: item.semanticLabel,
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 150),
        opacity: item.isDisabled ? 0.4 : 1,
        child: Material(
          key: item.buttonKey,
          color: bgColor,
          shape: const CircleBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: item.isDisabled ? null : item.onTap,
            child: SizedBox.square(
              dimension: theme.controlButtonSize,
              child: Icon(item.icon, color: iconColor, size: 26),
            ),
          ),
        ),
      ),
    );
  }
}
