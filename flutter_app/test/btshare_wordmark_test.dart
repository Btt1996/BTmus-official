// BTshare wordmark (Ahmed 2026-12-27): BT logo mark + "share"
// lowercase in btfontbeja Bold, semantics "BTshare".
import 'package:btmu/features/connect/btshare_wordmark.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('wordmark renders logo + share with BTshare semantics',
      (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: Center(child: BtshareWordmark(height: 24))),
    ));
    expect(find.byType(Image), findsOneWidget);
    expect(find.text('share'), findsOneWidget);
    expect(find.bySemanticsLabel('BTshare'), findsOneWidget);
    final share = tester.widget<Text>(find.text('share'));
    expect(share.style?.fontFamily, 'btfontbeja');
    expect(share.style?.fontWeight, FontWeight.w700);
    handle.dispose();
  });

  testWidgets('action label is prefix + wordmark', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: Center(child: BtshareActionLabel('Add'))),
    ));
    expect(find.text('Add '), findsOneWidget);
    expect(find.byType(BtshareWordmark), findsOneWidget);
  });
}
