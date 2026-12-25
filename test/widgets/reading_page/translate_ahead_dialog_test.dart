import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/service/translate/translate_ahead.dart';
import 'package:anx_reader/widgets/reading_page/translate_ahead_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Player extends Fake implements EpubPlayerState {
  @override
  final translateAhead = ValueNotifier<TranslateAhead?>(null);
  final reply = Completer<List<String>>();
  var untranslated = ['olá mundo', 'adeus'];
  final scopes = <bool>[];
  var ai = true;

  @override
  Future<TranslateAheadPlan> planTranslateAhead({required bool book}) async {
    scopes.add(book);
    return TranslateAheadPlan(
      untranslated,
      batchSize: 1,
      wordWise: true,
      ai: ai,
    );
  }

  @override
  TranslateAhead startTranslateAhead(TranslateAheadPlan plan) {
    final job = TranslateAhead(plan.batches, (_) => reply.future);
    translateAhead.value = job;
    job.run();
    return job;
  }

  @override
  String toString({DiagnosticLevel minLevel = DiagnosticLevel.info}) =>
      'player';
}

void main() {
  testWidgets('shows the estimate first, then progress and a stop button', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    final player = _Player();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showTranslateAheadDialog(context, player),
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(
      find.text('To translate: 3 words, requests: about 2.'),
      findsOneWidget,
    );
    expect(player.translateAhead.value, isNull, reason: 'nothing is sent yet');

    player.ai = false;
    await tester.tap(find.text('Whole book'));
    await tester.pumpAndSettle();
    expect(player.scopes, [false, true]);
    expect(
      find.textContaining('About 13 characters will be sent to '),
      findsOneWidget,
    );

    await tester.tap(find.text('Translate'));
    await tester.pump();
    expect(find.text('Paragraphs translated: 0 of 2'), findsOneWidget);

    // Closing the dialog keeps the work going.
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open'));
    await tester.pump(const Duration(seconds: 1));
    player.untranslated = [];
    await tester.tap(find.text('Stop'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Stopped.'), findsOneWidget);
    expect(find.text('Everything is already translated.'), findsOneWidget);
    player.reply.complete(['ok']);
    await tester.pumpAndSettle();
    expect(player.translateAhead.value!.status, TranslateAheadStatus.cancelled);
  });
}
