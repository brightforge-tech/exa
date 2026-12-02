import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Wraps a chat bubble so a tap copies [text] to the clipboard.
///
/// Buttons inside the bubble (quick actions, read aloud) still get their own
/// taps: they win the gesture arena over this outer detector.
class CopyOnTap extends StatelessWidget {
  const CopyOnTap({super.key, required this.text, required this.child});

  final String text;
  final Widget child;

  Future<void> _copy(BuildContext context) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    await Clipboard.setData(ClipboardData(text: text));
    HapticFeedback.lightImpact();
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(
          content: Text('Copied to clipboard'),
          duration: Duration(seconds: 1),
          behavior: SnackBarBehavior.floating,
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    if (text.trim().isEmpty) return child;
    return Semantics(
      onTapHint: 'Copy message',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _copy(context),
        child: child,
      ),
    );
  }
}
