import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hintdot_flutter/hintdot_flutter.dart';

void main() {
  test('the version sent with every batch is the package version, release candidate included', () {
    final pubspec = File('pubspec.yaml').readAsLinesSync();
    final line = pubspec.firstWhere((l) => l.startsWith('version:'));
    expect(HintDot.version, line.substring('version:'.length).trim());
  });
}
