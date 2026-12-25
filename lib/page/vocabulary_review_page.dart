import 'package:anx_reader/dao/vocabulary.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/vocabulary.dart';
import 'package:flutter/material.dart';

/// A short session over the words marked as learning.
class VocabularyReviewPage extends StatefulWidget {
  const VocabularyReviewPage({super.key});
  @override
  State<VocabularyReviewPage> createState() => _VocabularyReviewPageState();
}

class _VocabularyReviewPageState extends State<VocabularyReviewPage> {
  List<VocabularyCard>? _queue;
  bool _shown = false, _busy = false, _failed = false;
  int _finished = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final cards = await vocabularyDao.reviewCards();
      if (!mounted) return;
      setState(() {
        _queue = cards;
        _shown = _failed = false;
        _finished = 0;
      });
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  /// A null [save] means "forgot": the word returns at the end of the session.
  Future<void> _answer(Future<void> Function(String wordId)? save) async {
    final queue = _queue!;
    final card = queue.first;
    setState(() => _busy = true);
    try {
      await save?.call(card.wordId);
      if (!mounted) return;
      setState(() {
        queue.removeAt(0);
        save == null ? queue.add(card) : _finished++;
        _shown = false;
      });
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(L10n.of(context).vocabularySaveError)),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(l.vocabularyReview)),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: _body(l, context),
        ),
      ),
    );
  }

  Widget _body(L10n l, BuildContext context) {
    if (_failed) {
      return Center(
        child: TextButton(onPressed: _load, child: Text(l.vocabularyLoadError)),
      );
    }
    final queue = _queue;
    if (queue == null) return const Center(child: CircularProgressIndicator());
    if (queue.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _finished == 0
                  ? l.vocabularyReviewEmpty
                  : l.vocabularyReviewDone(_finished),
              textAlign: TextAlign.center,
            ),
            if (_finished > 0) ...[
              const SizedBox(height: 16),
              FilledButton(
                onPressed: _load,
                child: Text(l.vocabularyReviewMore),
              ),
            ],
          ],
        ),
      );
    }
    final card = queue.first;
    final theme = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LinearProgressIndicator(value: _finished / (_finished + queue.length)),
        Expanded(
          child: Center(
            child: SingleChildScrollView(
              child: Column(
                children: [
                  Text(
                    card.word,
                    style: theme.headlineMedium,
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 16),
                  Text(
                    card.contextText,
                    style: theme.bodyLarge,
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    card.bookTitle,
                    style: theme.bodySmall,
                    textAlign: TextAlign.center,
                  ),
                  if (_shown) ...[
                    const Divider(height: 40),
                    Text(
                      card.translation,
                      style: theme.titleLarge,
                      textAlign: TextAlign.center,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
        if (!_shown)
          FilledButton(
            onPressed: () => setState(() => _shown = true),
            child: Text(l.vocabularyReviewShow),
          )
        else
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton(
                onPressed: _busy ? null : () => _answer(null),
                child: Text(l.vocabularyReviewForgot),
              ),
              FilledButton(
                onPressed:
                    _busy ? null : () => _answer(vocabularyDao.markReviewed),
                child: Text(l.vocabularyReviewRemembered),
              ),
              TextButton(
                onPressed: _busy
                    ? null
                    : () => _answer(
                          (id) => vocabularyDao.setStatus(
                              id, VocabularyStatus.known),
                        ),
                child: Text(l.vocabularyKnown),
              ),
            ],
          ),
      ],
    );
  }
}
