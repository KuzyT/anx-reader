import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/dao/vocabulary.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/vocabulary.dart';
import 'package:anx_reader/page/vocabulary_review_page.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.path);
  final String path;
  @override
  Future<String> getApplicationDocumentsPath() async => path;
  @override
  Future<String> getApplicationSupportPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  testWidgets('review repeats forgotten words and moves remembered ones back', (
    tester,
  ) async {
    late Directory dir;
    Future<T> real<T>(Future<T> Function() body) async =>
        (await tester.runAsync(body)) as T;
    Future<void> save(
      String word,
      String translation, {
      String context = 'text',
      VocabularyStatus status = VocabularyStatus.learning,
    }) =>
        vocabularyDao.save(
          sourceLanguage: 'pt',
          targetLanguage: 'ru',
          word: word,
          translation: translation,
          contextText: context,
          bookId: 1,
          bookTitle: 'Book',
          chapter: 'Chapter',
          cfi: '',
          status: status,
        );
    // Database steps finish in real time, their continuations on a pump.
    Future<void> settle() async {
      for (var i = 0; i < 25; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
    }

    Future<void> tap(String label) async {
      await tester.tap(find.text(label));
      await settle();
    }

    await real(() async {
      dir = await Directory.systemTemp.createTemp('anx-review-test-');
      documentPath = dir.path;
      PathProviderPlatform.instance = _TestPaths(dir.path);
      invalidateDocumentsPathCache();
      await Directory('${dir.path}/file').create();
      await Directory('${dir.path}/cover').create();
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();
      await L10n.delegate.load(const Locale('en'));
      await save('falar', 'говорить', context: 'Ele falou.');
      await save('mundo', 'мир', context: 'Olá, mundo!');
      await save('mundo', 'мир', context: 'O mundo é grande.');
      await save('casa', 'дом');
      await save('sol', 'солнце', status: VocabularyStatus.known);
    });
    try {
      final words = await real(() async => (await vocabularyDao.reviewCards()));
      expect(words.map((card) => card.word), ['falar', 'mundo', 'casa']);

      await tester.pumpWidget(
        const MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          locale: Locale('en'),
          home: VocabularyReviewPage(),
        ),
      );
      await settle();
      expect(find.text('falar'), findsOneWidget);
      expect(find.text('Ele falou.'), findsOneWidget);
      expect(find.text('говорить'), findsNothing);
      await tap('Show translation');
      expect(find.text('говорить'), findsOneWidget);
      await tap('Forgot');
      expect(find.text('mundo'), findsOneWidget);
      await tap('Show translation');
      await tap('Remembered');
      expect(find.text('casa'), findsOneWidget);
      await tap('Show translation');
      await tap('I know this');
      expect(find.text('falar'), findsOneWidget, reason: 'forgotten returns');
      await tap('Show translation');
      await tap('Remembered');
      expect(find.text('Words reviewed: 3'), findsOneWidget);

      final next = await real(() => vocabularyDao.reviewCards());
      expect(next.map((card) => card.word), ['mundo', 'falar']);
      expect(
        await real(() => vocabularyDao.statuses('pt')),
        containsPair('casa', 'known'),
      );
    } finally {
      await tester.runAsync(() async {
        await DBHelper.close();
        documentPath = '';
        await dir.delete(recursive: true);
      });
    }
  });
}
