import 'package:anx_reader/service/translate/translate_ahead.dart';
import 'package:anx_reader/service/translate/word_wise.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('dictionary forms survive parsing, levels and saving', () {
    const marked =
        '[falou|сказал|a1|falar] e [mundo|мир|a1|Mundo] [foi|был||ser]';
    final hints = WordWiseText('falou e mundo foi', marked);
    // The same word is not a separate dictionary form.
    expect(
      hints.markedText,
      '[falou|сказал|a1|falar] e [mundo|мир|a1] [foi|был||ser]',
    );
    expect(
      hints.withLevels({'falou': 'b2'}).markedText,
      startsWith('[falou|сказал|b2|falar]'),
    );
    expect(
      WordWiseText('falou', '[["falou","сказал","a1","falar"]]').markedText,
      '[falou|сказал|a1|falar]',
    );
    // Hints cached before dictionary forms existed.
    expect(
      WordWiseText('falou', '[falou|сказал|a1]').markedText,
      '[falou|сказал|a1]',
    );
  });

  test('estimate counts words and splits long text into short requests', () {
    final plan = TranslateAheadPlan(
      ['olá mundo', 'Olá', 'x' * 1990],
      batchSize: 2,
      wordWise: true,
      ai: true,
    );
    expect(plan.batches.map((batch) => batch.length), [2, 1]);
    expect(plan.words, 4);
    expect(plan.characters, 'olá'.length + 'mundo'.length + 1990);
    expect(plan.tokens, greaterThan(2000));
  });

  TranslateAhead job(
    List<List<String>> batches,
    Future<List<String>> Function(List<String>) translate,
  ) =>
      TranslateAhead(batches, translate, rateLimitPause: Duration.zero);

  test(
    'retries only failed texts and reports what stayed untranslated',
    () async {
      final calls = <List<String>>[];
      final run = job(
        [
          ['a', 'b'],
          ['c'],
        ],
        (texts) async {
          calls.add(texts);
          return [
            for (final text in texts) text == 'b' ? '__ANX_RETRY__' : 'ok',
          ];
        },
      );
      await run.run();
      expect(calls, [
        ['a', 'b'],
        ['b'],
        ['c'],
      ]);
      expect(
        (run.done, run.failed, run.status),
        (2, 1, TranslateAheadStatus.done),
      );
    },
  );

  test('waits out rate limits but gives up on a lasting one', () async {
    var calls = 0;
    final recovered = job([
      ['a'],
    ], (texts) async => [++calls < 3 ? '__ANX_RATE_LIMIT__' : 'ok']);
    await recovered.run();
    expect((recovered.done, recovered.status), (1, TranslateAheadStatus.done));

    calls = 0;
    final limited = job(
      [
        ['a'],
      ],
      (texts) async {
        calls++;
        return ['__ANX_RATE_LIMIT__'];
      },
    );
    await limited.run();
    expect((calls, limited.status), (5, TranslateAheadStatus.failed));
  });

  test(
    'stops at once on missing settings, broken service and user request',
    () async {
      var calls = 0;
      final batches = List.generate(10, (i) => ['$i']);
      final unset = job(batches, (texts) async {
        calls++;
        return ['__ANX_CONFIG_REQUIRED__'];
      });
      await unset.run();
      expect((calls, unset.status), (1, TranslateAheadStatus.failed));

      calls = 0;
      final broken = job(batches, (texts) async {
        calls++;
        throw StateError('offline');
      });
      await broken.run();
      // Two attempts for each of three batches in a row.
      expect((calls, broken.status), (6, TranslateAheadStatus.failed));

      calls = 0;
      late final TranslateAhead stopped;
      stopped = job(batches, (texts) async {
        if (++calls == 2) stopped.cancel();
        return ['ok'];
      });
      await stopped.run();
      await stopped.ended;
      expect((calls, stopped.status), (2, TranslateAheadStatus.cancelled));
    },
  );
}
