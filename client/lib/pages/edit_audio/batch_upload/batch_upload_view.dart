// batch_upload_view.dart
//
// What EditAudioPage shows during / after a batch upload (see batch_upload_notifier.dart).
//
// BatchMode.stopOnFailure:
//   running           -> progress + the list of files
//   failed / cancelled-> the last successful audio and the one that failed, then the full list
//   done              -> the list of files, each with an Edit button
//
// BatchMode.skipFailures (_SkipFailuresView), in every phase:
//   progress, then "Not uploaded" (each failed file has its own Retry button, "Retry all failed" sits on top of
//   the list) and "Uploaded" (each with an Edit button). A retry that fails again only updates its row; nothing
//   leaves the lists until the user presses "Start over".

import 'dart:async';

import 'package:avarim/pages/edit_audio/batch_upload/batch_upload_notifier.dart';
import 'package:avarim/pages/edit_audio/edit_audio_notifier.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class BatchUploadView extends ConsumerWidget {
  const BatchUploadView({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(batchUploadProvider);
    if (s.mode == BatchMode.skipFailures) return _SkipFailuresView(state: s);

    final notifier = ref.read(batchUploadProvider.notifier);
    final theme = Theme.of(context);

    final total = s.items.length;
    final doneCount = s.doneCount;
    final stopped = s.phase == BatchPhase.failed || s.phase == BatchPhase.cancelled;
    final notUploaded = s.items.where((i) => i.status == BatchItemStatus.skipped || i.status == BatchItemStatus.cancelled).length;

    // Opens that audio in the editor (the page then offers "Back to uploads").
    void edit(String id) => unawaited(ref.read(audioUploadProvider.notifier).openExisting(id));

    final tiles = [for (final it in s.items) _ItemTile(item: it, onEdit: it.status == BatchItemStatus.done && it.id != null ? () => edit(it.id!) : null)];

    final title = switch (s.phase) {
      BatchPhase.running => 'Uploading audio ${doneCount + 1} of $total',
      BatchPhase.failed => 'Upload stopped',
      BatchPhase.cancelled => 'Upload cancelled',
      BatchPhase.done => 'All $total audios uploaded',
      BatchPhase.idle => '',
    };

    final last = s.lastSucceeded;
    final failed = s.failedItem;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(title, style: theme.textTheme.titleLarge),
        const SizedBox(height: 8),
        Text(
          s.phase == BatchPhase.running
              ? 'Each audio is uploaded after the previous one has finished processing. Keep this page open.'
              : '$doneCount of $total uploaded.',
          style: theme.textTheme.bodyMedium,
        ),
        const SizedBox(height: 12),
        LinearProgressIndicator(value: total == 0 ? 0 : doneCount / total),
        const SizedBox(height: 16),

        if (stopped) ...[
          Card(
            child: ListTile(
              leading: Icon(Icons.check_circle_outline, color: last == null ? theme.colorScheme.outline : Colors.green),
              title: Text(last?.audio.name ?? 'No audio was uploaded successfully'),
              subtitle: Text(last == null ? 'Last successful upload' : 'Last successful upload · ${last.id}'),
              trailing: last?.id == null ? null : TextButton(onPressed: () => edit(last!.id!), child: const Text('Edit')),
            ),
          ),
          if (failed != null)
            Card(
              color: theme.colorScheme.errorContainer,
              child: ListTile(
                leading: Icon(Icons.error_outline, color: theme.colorScheme.error),
                title: Text(failed.audio.name),
                subtitle: Text('Failed: ${failed.error ?? 'Unknown error'}'),
                isThreeLine: true,
              ),
            ),
          if (notUploaded > 0)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text('$notUploaded more ${notUploaded == 1 ? 'file was' : 'files were'} not uploaded.', style: theme.textTheme.bodySmall),
            ),
          ExpansionTile(title: Text('All files ($total)'), children: tiles),
        ] else
          ...tiles,

        const SizedBox(height: 24),
        Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            if (s.phase == BatchPhase.running) OutlinedButton(onPressed: notifier.cancel, child: const Text('Cancel')),
            if (stopped) FilledButton(onPressed: notifier.retry, child: Text(s.phase == BatchPhase.failed ? 'Retry' : 'Resume')),
            if (s.phase != BatchPhase.running)
              OutlinedButton(onPressed: notifier.reset, child: Text(s.phase == BatchPhase.done ? 'Upload more' : 'Start over')),
          ],
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// skipFailures: results with retry
// ---------------------------------------------------------------------------

class _SkipFailuresView extends ConsumerWidget {
  const _SkipFailuresView({required this.state});

  final BatchUploadState state;

  /// "Start over" is the only thing that clears the lists, so it asks first while files are still not uploaded.
  Future<void> _startOver(BuildContext context, BatchUploadNotifier notifier, int notUploaded) async {
    if (notUploaded > 0) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Start over?'),
          content: Text(
            '$notUploaded ${notUploaded == 1 ? 'audio was' : 'audios were'} not uploaded. Starting over clears this list. '
            'Audios that were uploaded stay on the server.',
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Start over')),
          ],
        ),
      );
      if (ok != true || !context.mounted) return;
    }
    notifier.reset();
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = state;
    final notifier = ref.read(batchUploadProvider.notifier);
    final theme = Theme.of(context);

    final total = s.items.length;
    final uploaded = s.doneCount;
    final notUploaded = total - uploaded; // failed + waiting + in flight
    final failed = s.retryableCount; // what Retry can act on
    final running = s.phase == BatchPhase.running;

    // Opens that audio in the editor (the page then offers "Back to uploads").
    void edit(String id) => unawaited(ref.read(audioUploadProvider.notifier).openExisting(id));

    // Every file is in exactly one of the two lists, in the order it was picked. A file only leaves
    // "Not uploaded" once it is done, so a retry that fails again just updates its row.
    final pendingTiles = [
      for (final (i, it) in s.items.indexed)
        if (it.status != BatchItemStatus.done)
          _ItemTile(key: ValueKey('batch-item-$i'), item: it, retryable: it.canRetry, onRetry: running ? null : () => notifier.retryItem(i)),
    ];
    final uploadedTiles = [
      for (final (i, it) in s.items.indexed)
        if (it.status == BatchItemStatus.done) _ItemTile(key: ValueKey('batch-item-$i'), item: it, onEdit: it.id == null ? null : () => edit(it.id!)),
    ];

    final title = switch (s.phase) {
      BatchPhase.running => 'Uploading audios…',
      BatchPhase.cancelled => 'Upload cancelled',
      BatchPhase.done when failed == 0 => 'All $total audios uploaded',
      BatchPhase.done => 'Finished: $uploaded uploaded, $failed failed',
      _ => '',
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(title, style: theme.textTheme.titleLarge),
        const SizedBox(height: 8),
        Text(
          running
              ? 'Audios are uploaded one at a time, each after the previous one has finished processing. A failed audio is skipped. Keep this page open.'
              : '$uploaded of $total uploaded.',
          style: theme.textTheme.bodyMedium,
        ),
        const SizedBox(height: 12),
        LinearProgressIndicator(value: total == 0 ? 0 : uploaded / total),
        const SizedBox(height: 16),

        if (pendingTiles.isNotEmpty) ...[
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 12,
            runSpacing: 8,
            children: [
              Text('Not uploaded ($notUploaded)', style: theme.textTheme.titleMedium),
              if (failed > 0)
                FilledButton.icon(
                  onPressed: running ? null : notifier.retryAllFailed,
                  icon: const Icon(Icons.refresh),
                  label: Text('Retry all failed ($failed)'),
                ),
            ],
          ),
          const SizedBox(height: 4),
          ...pendingTiles,
          const SizedBox(height: 8),
        ],

        if (uploadedTiles.isNotEmpty)
          ExpansionTile(
            key: const ValueKey('batch-uploaded'),
            initiallyExpanded: true,
            tilePadding: EdgeInsets.zero,
            title: Text('Uploaded ($uploaded)', style: theme.textTheme.titleMedium),
            children: uploadedTiles,
          ),

        const SizedBox(height: 24),
        Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            if (running)
              OutlinedButton(onPressed: notifier.cancel, child: const Text('Cancel'))
            else
              OutlinedButton(
                onPressed: () => _startOver(context, notifier, notUploaded),
                child: Text(notUploaded == 0 ? 'Upload more' : 'Start over'),
              ),
          ],
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// One row
// ---------------------------------------------------------------------------

class _ItemTile extends StatelessWidget {
  const _ItemTile({super.key, required this.item, this.onEdit, this.onRetry, this.retryable = false});

  final BatchItem item;
  final VoidCallback? onEdit;

  /// With [retryable] the row shows a Retry button instead of Edit; it is disabled while [onRetry] is null
  /// (a run is in progress).
  final bool retryable;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    final (icon, color) = switch (item.status) {
      BatchItemStatus.pending => (Icons.schedule, theme.colorScheme.outline),
      BatchItemStatus.uploading => (Icons.cloud_upload_outlined, theme.colorScheme.primary),
      BatchItemStatus.processing => (Icons.hourglass_top, theme.colorScheme.primary),
      BatchItemStatus.done => (Icons.check_circle_outline, Colors.green),
      BatchItemStatus.failed => (Icons.error_outline, theme.colorScheme.error),
      BatchItemStatus.cancelled || BatchItemStatus.skipped => (Icons.block, theme.colorScheme.outline),
    };

    final Widget? subtitle = switch (item.status) {
      BatchItemStatus.pending => const Text('Waiting'),
      BatchItemStatus.uploading => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Uploading… ${(item.progress * 100).round()}%'),
          const SizedBox(height: 4),
          LinearProgressIndicator(value: item.progress),
        ],
      ),
      BatchItemStatus.processing => const Text('Processing on the server…'),
      BatchItemStatus.done => null,
      BatchItemStatus.failed => Text(item.error ?? 'Failed'),
      BatchItemStatus.cancelled => Text(item.id == null ? 'Cancelled' : 'Cancelled (the server may still finish processing it)'),
      BatchItemStatus.skipped => const Text('Not uploaded'),
    };

    final Widget? trailing = retryable
        ? TextButton.icon(onPressed: onRetry, icon: const Icon(Icons.refresh, size: 18), label: const Text('Retry'))
        : (onEdit == null ? null : TextButton(onPressed: onEdit, child: const Text('Edit')));

    return ListTile(
      dense: true,
      leading: Icon(icon, color: color),
      title: Text(item.audio.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: subtitle,
      trailing: trailing,
    );
  }
}
