import 'package:flutter/material.dart';

import 'screens/radar_map_screen.dart';
import 'translate/language_preference.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(RindoApp(english: await loadEnglishPreference()));
}

/// Root widget: the Material theme plus the single map screen.
class RindoApp extends StatelessWidget {
  const RindoApp({super.key, this.english});

  /// The saved language choice, or null to follow the phone.
  final bool? english;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Rindo',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.blueGrey),
        useMaterial3: true,
      ),
      home: RadarMapScreen(english: english),
    );
  }
}
