import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:btmu/app/theme/bt_flow_tokens.dart';
import 'package:btmu/app/widgets/bt_controls_family.dart';

// 4.3.1 PLAYER lane (items 3, 8, 10): oil specs carry ONE clear
// dominant colour, minimum white, and Lyrics has no green.
void main() {
  double weightOf(BtOilSpec spec, Color color) => spec.blobs
      .where((b) => b.$1 == color)
      .fold(0.0, (sum, b) => sum + b.$2);

  (Color, double) heaviest(BtOilSpec spec) =>
      spec.blobs.reduce((a, b) => a.$2 >= b.$2 ? a : b);

  bool isBlueish(Color c) => c.b > c.r && c.b >= c.g;

  test('lyrics: deep-sea blue dominant, crimson accent, NO green', () {
    const spec = BtOilSpec.lyrics;
    expect(spec.base, BtFlowColors.deepSea);
    expect(isBlueish(heaviest(spec).$1), isTrue);
    expect(weightOf(spec, BtFlowColors.crimsonBright), greaterThan(0));
    expect(weightOf(spec, BtFlowColors.crimsonBright), lessThan(0.5));
    // No green-dominant colour anywhere in the recipe.
    for (final (color, _) in spec.blobs) {
      expect(color.g > color.b && color.g > color.r, isFalse,
          reason: 'green blob in lyrics spec: $color');
    }
    expect(spec.base.g > spec.base.b, isFalse);
    // Minimum white: no ivory in the oil.
    expect(weightOf(spec, BtFlowColors.ivory), 0);
  });

  test('shuffle: deep blue dominant, red accent, no ivory oil', () {
    const spec = BtOilSpec.shuffle;
    expect(spec.base, isNot(BtFlowColors.ivory));
    expect(isBlueish(heaviest(spec).$1), isTrue);
    expect(weightOf(spec, BtFlowColors.ivory), 0);
    expect(weightOf(spec, BtFlowColors.crimsonBright),
        lessThan(heaviest(spec).$2));
  });

  test('repeat: darker soft blue 0xFF3E7CB1 dominant, red accent', () {
    const spec = BtOilSpec.repeat;
    expect(spec.base, const Color(0xFF3E7CB1));
    expect(heaviest(spec).$1, const Color(0xFF3E7CB1));
    expect(weightOf(spec, BtFlowColors.ivory), lessThanOrEqualTo(0.12));
  });

  test('previous/next: blue dominant, ivory trace only (0.12)', () {
    for (final spec in [BtOilSpec.previous, BtOilSpec.next]) {
      expect(isBlueish(heaviest(spec).$1), isTrue);
      expect(weightOf(spec, BtFlowColors.ivory), 0.12);
    }
  });

  test('bubble (play/pause): all colours, blue dominant, ivory 0.35', () {
    const spec = BtOilSpec.bubble;
    expect(isBlueish(heaviest(spec).$1), isTrue);
    expect(weightOf(spec, BtFlowColors.ivory), 0.35);
    expect(weightOf(spec, BtFlowColors.crimsonBright), greaterThan(0));
    expect(spec.blobs.length, greaterThanOrEqualTo(4));
  });

  test('no transport spec is white/ivory dominant', () {
    for (final spec in [
      BtOilSpec.shuffle,
      BtOilSpec.previous,
      BtOilSpec.bubble,
      BtOilSpec.next,
      BtOilSpec.repeat,
      BtOilSpec.lyrics,
    ]) {
      expect(heaviest(spec).$1, isNot(BtFlowColors.ivory));
      expect(spec.base, isNot(BtFlowColors.ivory));
    }
  });
}
