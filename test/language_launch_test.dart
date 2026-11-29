import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rindo/main.dart';
import 'package:rindo/translate/language_preference.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Launches the whole app, because the language choice selects the base map:
/// an app that forgot it would open in a dead zone on the map it cannot show.
void main() {
  late Directory root;

  Future<void> launch(WidgetTester t, {bool? english}) async {
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => root.path,
    );
    await t.pumpWidget(RindoApp(english: english));
    await t.pump(const Duration(milliseconds: 500));
  }

  // The base map is the only tile layer with these addresses.
  bool onMap(WidgetTester t, String host) => t
      .widgetList<TileLayer>(find.byType(TileLayer))
      .any((l) => l.urlTemplate!.contains(host));

  setUp(() async {
    SharedPreferences.setMockInitialValues({'disclaimer-seen-v2': true});
    root = await Directory.systemTemp.createTemp('language_launch_test');
  });
  tearDown(() => root.delete(recursive: true));

  testWidgets('a choice of Japanese survives a restart on an English phone', (
    t,
  ) async {
    await launch(t);
    expect(onMap(t, 'arcgisonline'), isTrue, reason: 'the phone is English');

    await t.tap(find.byTooltip('Show the original Japanese'));
    await t.pump(const Duration(milliseconds: 500));
    expect(onMap(t, 'cyclosm'), isTrue);

    // Restart: a new app that reads what the last one saved.
    await t.pumpWidget(const SizedBox());
    await launch(t, english: await loadEnglishPreference());
    expect(onMap(t, 'cyclosm'), isTrue);
    expect(onMap(t, 'arcgisonline'), isFalse);

    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 2));
  });
}
