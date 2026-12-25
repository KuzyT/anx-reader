import 'dart:async';

import 'package:anx_reader/service/translate/word_wise.dart';
import 'package:flutter/foundation.dart';

/// What would be sent to the translator, for the estimate shown before starting.
class TranslateAheadPlan {
  TranslateAheadPlan(
    this.texts, {
    required int batchSize,
    required this.wordWise,
    required this.ai,
  })
  // Short requests keep the page being read from waiting behind a long one.
  : batches = translationChunks(
          texts,
          maxTexts: batchSize < 1 ? 1 : batchSize,
          maxChars: 2000,
        ).toList();

  final List<String> texts;
  final List<List<String>> batches;
  final bool wordWise, ai;

  late final List<String> _words = texts
      .expand((text) => wordWiseTokenPattern.allMatches(text))
      .map((match) => match[0]!)
      .toList();
  int get words => _words.length;

  /// Word-by-word services are asked for each different word once.
  int get characters =>
      (wordWise ? _words.map((word) => word.toLowerCase()).toSet() : texts)
          .fold(0, (sum, text) => sum + text.length);

  /// Rough: instructions per request, the text itself and an answer that in
  /// word mode repeats every word with its translation, level and base form.
  int get tokens =>
      batches.length * (wordWise ? 1000 : 300) + words * (wordWise ? 18 : 5);
}

enum TranslateAheadStatus { running, done, cancelled, failed }

/// Translates batches one after another; results land in the translation cache.
class TranslateAhead extends ChangeNotifier {
  TranslateAhead(
    this.batches,
    this._translate, {
    this.rateLimitPause = const Duration(minutes: 1),
  });

  final List<List<String>> batches;
  final Future<List<String>> Function(List<String> texts) _translate;
  final Duration rateLimitPause;
  final _ended = Completer<void>();
  var _disposed = false;

  static const _maxRateLimits = 5, _maxFailedBatches = 3;

  int done = 0, failed = 0;
  var status = TranslateAheadStatus.running;
  late final int total = batches.fold(0, (sum, batch) => sum + batch.length);

  Future<void> get ended => _ended.future;

  void cancel() => _finish(TranslateAheadStatus.cancelled);

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  void _finish(TranslateAheadStatus value) {
    if (status != TranslateAheadStatus.running) return;
    status = value;
    _ended.complete();
    if (!_disposed) notifyListeners();
  }

  Future<void> run() async {
    var rateLimits = 0, failedBatches = 0;
    for (final batch in batches) {
      var missing = batch;
      for (var attempt = 0; missing.isNotEmpty && attempt < 2;) {
        List<String> results;
        try {
          results = await _translate(missing);
        } catch (_) {
          results = List.filled(missing.length, '__ANX_RETRY__');
        }
        if (status != TranslateAheadStatus.running) return;
        if (results.contains('__ANX_CANCELLED__')) {
          return _finish(TranslateAheadStatus.cancelled);
        }
        if (results.contains('__ANX_CONFIG_REQUIRED__')) {
          return _finish(TranslateAheadStatus.failed);
        }
        final limited = results.contains('__ANX_RATE_LIMIT__');
        missing = [
          for (var i = 0; i < missing.length; i++)
            if (isTranslationFailure(results[i])) missing[i],
        ];
        if (!limited) {
          rateLimits = 0;
          attempt++;
          continue;
        }
        if (++rateLimits >= _maxRateLimits) {
          return _finish(TranslateAheadStatus.failed);
        }
        await Future.any([Future<void>.delayed(rateLimitPause), ended]);
        if (status != TranslateAheadStatus.running) return;
      }
      done += batch.length - missing.length;
      failed += missing.length;
      failedBatches = missing.length == batch.length ? failedBatches + 1 : 0;
      if (failedBatches >= _maxFailedBatches) {
        return _finish(TranslateAheadStatus.failed);
      }
      if (!_disposed) notifyListeners();
    }
    _finish(TranslateAheadStatus.done);
  }
}
