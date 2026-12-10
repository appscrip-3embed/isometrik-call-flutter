part of 'isometrik_call_page.dart';

// WhatsApp-style bottom control bar: one frosted pill, round buttons.
// Active buttons are off-white with a dark icon; inactive are translucent
// with a white icon; end-call is red.

const Color _kControlActiveBg = Color(0xFFF4F1EA);
const Color _kControlActiveFg = Color(0xFF111B21);
const Color _kControlInactiveBg = Color(0x33FFFFFF);
const Color _kControlEndBg = Color(0xFFE9184A);
const Color _kControlBarBg = Color(0x8C3A3A3C);
const double _kControlButtonSize = 56;

class _CallControlBar extends StatelessWidget {
  const _CallControlBar({required this.items});

  final List<_CallControlItem> items;

  @override
  Widget build(BuildContext context) {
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
                color: _kControlBarBg,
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
    final bgColor = item.isDanger
        ? _kControlEndBg
        : item.isActive
        ? _kControlActiveBg
        : _kControlInactiveBg;
    final iconColor = item.isActive && !item.isDanger
        ? _kControlActiveFg
        : Colors.white;

    return Semantics(
      button: true,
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
              dimension: _kControlButtonSize,
              child: Icon(item.icon, color: iconColor, size: 26),
            ),
          ),
        ),
      ),
    );
  }
}
