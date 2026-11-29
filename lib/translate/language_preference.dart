import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _key = 'english';

/// The language the rider last chose with the あ/EN button, or null if they
/// have never used it. The app then follows the phone's language.
///
/// The choice also selects the base map, and only the Japanese one is kept on
/// disk. An app that forgot the choice would open in a dead zone on the map it
/// cannot show.
///
/// A failure to read it must never stop the app from opening.
Future<bool?> loadEnglishPreference() async {
  try {
    return (await SharedPreferences.getInstance()).getBool(_key);
  } catch (e) {
    debugPrint('Language preference not read: $e');
    return null;
  }
}

Future<void> saveEnglishPreference(bool english) async {
  try {
    await (await SharedPreferences.getInstance()).setBool(_key, english);
  } catch (e) {
    debugPrint('Language preference not saved: $e');
  }
}
