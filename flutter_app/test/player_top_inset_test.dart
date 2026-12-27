import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:btmu/features/player/full_screen_player.dart';

// Fix 1 (Ahmed 2026-12-27): Close (under the time) and More (under
// the battery) covered the status bar on iPhone XS Max because the
// player sheet (useSafeArea: false) strips MediaQuery padding.top.
// btPlayerTopInset must recover the inset from viewPadding, which
// the sheet does not strip.
void main() {
  test('stripped padding: inset comes from viewPadding (XS Max 44)', () {
    const mq = MediaQueryData(
      padding: EdgeInsets.zero,
      viewPadding: EdgeInsets.only(top: 44, bottom: 34),
    );
    expect(btPlayerTopInset(mq), 44);
  });

  test('unstripped padding still wins when larger', () {
    const mq = MediaQueryData(
      padding: EdgeInsets.only(top: 47),
      viewPadding: EdgeInsets.only(top: 44),
    );
    expect(btPlayerTopInset(mq), 47);
  });

  test('no notch: zero inset, controls keep their 10px margin', () {
    expect(btPlayerTopInset(const MediaQueryData()), 0);
  });
}
