import 'package:flutter_test/flutter_test.dart';
import 'package:rindo/translate/language_preference.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a rider who never chose a language has no preference', () async {
    SharedPreferences.setMockInitialValues({});
    expect(await loadEnglishPreference(), isNull);
  });

  test('the last choice is the one loaded', () async {
    SharedPreferences.setMockInitialValues({});
    await saveEnglishPreference(false);
    expect(await loadEnglishPreference(), isFalse);
    await saveEnglishPreference(true);
    expect(await loadEnglishPreference(), isTrue);
  });

  test('a value that cannot be read counts as no preference', () async {
    SharedPreferences.setMockInitialValues({'english': 'yes'});
    expect(await loadEnglishPreference(), isNull);
  });
}
