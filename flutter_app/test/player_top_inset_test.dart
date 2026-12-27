import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:btmu/features/player/full_screen_player.dart';

// Item 1 (4.3.1): Close (under the time) and More (under the
// battery) overlapped the status bar because the player sheet
// (useSafeArea: false) strips MediaQuery insets. The inset must
// come from the physical FlutterView (never stripped), maxed with
// whatever MediaQuery still reports.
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

  test('stripped MediaQuery: physical view inset wins (XS Max)', () {
    // Sheet stripped everything; view reports 132 physical px @3x.
    const mq = MediaQueryData();
    final viewTop = btPhysicalTopInset(132, 3);
    expect(viewTop, 44);
    expect(btPlayerTopInset(mq, viewTopInset: viewTop), 44);
  });

  test('view inset smaller than MediaQuery: MediaQuery wins', () {
    const mq = MediaQueryData(viewPadding: EdgeInsets.only(top: 47));
    expect(btPlayerTopInset(mq, viewTopInset: 44), 47);
  });

  test('physical conversion: DPR scaling and degenerate DPR', () {
    expect(btPhysicalTopInset(141, 3), 47);
    expect(btPhysicalTopInset(88, 2), 44);
    expect(btPhysicalTopInset(132, 0), 0);
    expect(btPhysicalTopInset(0, 3), 0);
  });
}
