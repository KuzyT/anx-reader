import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/service/translate/translate_ahead.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:flutter/material.dart';

/// Closing the dialog does not stop the work; reopening it shows the progress.
Future<void> showTranslateAheadDialog(
  BuildContext context,
  EpubPlayerState player,
) =>
    showDialog(context: context, builder: (_) => _TranslateAheadDialog(player));

class _TranslateAheadDialog extends StatefulWidget {
  const _TranslateAheadDialog(this.player);
  final EpubPlayerState player;
  @override
  State<_TranslateAheadDialog> createState() => _TranslateAheadDialogState();
}

class _TranslateAheadDialogState extends State<_TranslateAheadDialog> {
  bool _book = false, _failed = false;
  TranslateAheadPlan? _plan;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    final job = widget.player.translateAhead.value;
    job?.status == TranslateAheadStatus.running ? _countAfter(job!) : _count();
  }

  void _countAfter(TranslateAhead job) => job.ended.then((_) {
        if (mounted) _count();
      });

  Future<void> _count() async {
    final request = ++_request;
    setState(() {
      _plan = null;
      _failed = false;
    });
    try {
      final plan = await widget.player.planTranslateAhead(book: _book);
      if (mounted && request == _request) setState(() => _plan = plan);
    } catch (error) {
      AnxLog.warning('Translate ahead: could not read the book: $error');
      if (mounted && request == _request) setState(() => _failed = true);
    }
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: widget.player.translateAhead,
        builder: (context, job, _) => job == null
            ? _dialog(context, null)
            : ListenableBuilder(
                listenable: job,
                builder: (context, _) => _dialog(context, job),
              ),
      );

  Widget _dialog(BuildContext context, TranslateAhead? job) {
    final l = L10n.of(context);
    final running = job?.status == TranslateAheadStatus.running;
    final plan = _plan;
    return AlertDialog(
      title: Text(l.translateAheadTitle),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l.translateAheadHelp),
              const SizedBox(height: 16),
              if (job != null) ...[
                LinearProgressIndicator(
                  value: job.total == 0 ? 1 : job.done / job.total,
                ),
                const SizedBox(height: 8),
                Text(l.translateAheadProgress(job.done, job.total)),
                if (job.failed > 0) Text(l.translateAheadSkipped(job.failed)),
                if (!running)
                  Text(switch (job.status) {
                    TranslateAheadStatus.done => l.translateAheadDone,
                    TranslateAheadStatus.failed => l.translateAheadFailed,
                    _ => l.translateAheadStopped,
                  }),
                const SizedBox(height: 16),
              ],
              if (!running) ...[
                Wrap(
                  spacing: 8,
                  children: [
                    for (final book in [false, true])
                      ChoiceChip(
                        label: Text(
                          book ? l.translateAheadBook : l.translateAheadChapter,
                        ),
                        selected: _book == book,
                        onSelected: (_) {
                          _book = book;
                          _count();
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                if (_failed)
                  Text(l.translateAheadTextError)
                else if (plan == null) ...[
                  Text(l.translateAheadCounting),
                  const SizedBox(height: 8),
                  const LinearProgressIndicator(),
                ] else if (plan.texts.isEmpty)
                  Text(l.translateAheadReady)
                else ...[
                  Text(
                    l.translateAheadEstimate(plan.batches.length, plan.words),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    plan.ai
                        ? l.translateAheadTokens((plan.tokens / 1000).ceil())
                        : l.translateAheadCharacters(
                            plan.characters,
                            Prefs().fullTextTranslateService.getLabel(context),
                          ),
                  ),
                ],
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(MaterialLocalizations.of(context).closeButtonLabel),
        ),
        if (running)
          FilledButton(
            onPressed: job!.cancel,
            child: Text(l.translateAheadStop),
          )
        else
          FilledButton(
            onPressed: plan == null || plan.texts.isEmpty
                ? null
                : () {
                    _plan = null;
                    _countAfter(widget.player.startTranslateAhead(plan));
                  },
            child: Text(l.translateAheadStart),
          ),
      ],
    );
  }
}
