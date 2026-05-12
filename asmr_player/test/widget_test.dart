import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:asmr_player/main.dart';

void main() {
  testWidgets('App boots with MaterialApp', (WidgetTester tester) async {
    await tester.pumpWidget(const AmsrApp());
    expect(find.byType(MaterialApp), findsOneWidget);
  });
}
