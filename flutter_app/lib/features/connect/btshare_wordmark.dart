// BTshare wordmark (Ahmed 2026-12-27, exact image): the BT logo mark
// itself (organic split-B + bold T) followed by a space and "share"
// lowercase in btfontbeja Bold (DM Sans derivative, SIL OFL 1.1 —
// assets/fonts/btfontbeja-OFL.txt; font loaded in main.dart via
// FontLoader from ci/fonts/btfontbeja-Bold.ttf.b64, the push-safe
// route Plus Jakarta already uses). Used wherever BTshare is named
// as a heading/button/row; plain text form remains "BTshare".
import 'package:flutter/material.dart';

class BtshareWordmark extends StatelessWidget {
  const BtshareWordmark({super.key, this.height = 22, this.color});

  /// Logo mark height; "share" is sized so its ascender matches it,
  /// as in Ahmed's image.
  final double height;

  /// Ink for logo + word. Defaults to the ambient text colour, so it
  /// is ivory/white on dark and #141413-family on light.
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final ink = color ??
        DefaultTextStyle.of(context).style.color ??
        Theme.of(context).colorScheme.onSurface;
    final light = ink.computeLuminance() < 0.5;
    return Semantics(
      label: 'BTshare',
      child: ExcludeSemantics(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Image.asset(
              light
                  ? 'assets/images/bt_logo_black.png'
                  : 'assets/images/bt_logo_white.png',
              height: height,
              width: height * 900 / 431,
              fit: BoxFit.contain,
              gaplessPlayback: true,
              // Never an empty name: if the asset ever fails, draw BT
              // in the wordmark font instead of nothing.
              errorBuilder: (_, __, ___) => Text(
                'BT',
                style: TextStyle(
                  fontFamily: 'btfontbeja',
                  fontSize: height * 1.05,
                  fontWeight: FontWeight.w700,
                  height: 1,
                  color: ink,
                ),
              ),
            ),
            SizedBox(width: height * 0.22),
            Text(
              'share',
              style: TextStyle(
                fontFamily: 'btfontbeja',
                fontSize: height * 1.05,
                fontWeight: FontWeight.w700,
                height: 1,
                color: ink,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// "Add [wordmark]" / "Open [wordmark]" style button label.
class BtshareActionLabel extends StatelessWidget {
  const BtshareActionLabel(this.prefix,
      {super.key, this.height = 15, this.color});

  final String prefix;
  final double height;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('$prefix '),
        BtshareWordmark(height: height, color: color),
      ],
    );
  }
}
