// cache_settings_section.dart
//
// The "Cache storage" section of the settings page: how much of the cache is used and left, the limit it may grow
// to (2 GB until the user picks another), a button to change that limit, and what the browser allows.
//
// Only shown where a cache exists (the web client for now); everywhere else it renders nothing.

import 'dart:math' as math;

import 'package:avarim/cache/cache.dart';
import 'package:avarim/components/button.dart';
import 'package:avarim/components/global/audio_cache_service.dart';
import 'package:avarim/components/global/notification_service.dart';
import 'package:avarim/l10n/app_localizations.dart';
import 'package:avarim/lib/talker.dart';
import 'package:avarim/pages/settings/cache_limits.dart';
import 'package:flutter/material.dart';

class CacheSettingsSection extends StatefulWidget {
  const CacheSettingsSection({super.key});

  @override
  State<CacheSettingsSection> createState() => _CacheSettingsSectionState();
}

/// Everything the section shows, read at one moment.
class _CacheSnapshot {
  _CacheSnapshot({required this.info, required this.bytesByKind, required this.pinnedBytes});

  final StorageInfo info;
  final Map<CacheKind, int> bytesByKind;

  /// Pinned (offline) entries are never evicted, so the limit cannot go below their size.
  final int pinnedBytes;

  /// The most the browser lets the cache grow to, or null when it does not say.
  int? get maxSettable => maxSettableLimit(quota: info.quotaBytes, usage: info.usageBytes, cacheUsed: info.cacheUsedBytes);
}

class _CacheSettingsSectionState extends State<CacheSettingsSection> {
  _CacheSnapshot? _snapshot;
  bool _available = true; // false: this platform has no cache
  bool _loading = true;
  bool _failed = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    try {
      final cache = await AudioCacheService.instance.cache;
      if (!mounted) return;
      if (cache == null) {
        setState(() {
          _available = false;
          _loading = false;
        });
        return;
      }

      final info = await cache.getStorageInfo();
      final entries = await cache.list();
      if (!mounted) return;

      final bytesByKind = {for (final kind in CacheKind.values) kind: 0};
      var pinnedBytes = 0;
      for (final entry in entries) {
        bytesByKind[entry.kind] = bytesByKind[entry.kind]! + entry.sizeBytes;
        if (entry.pinned) pinnedBytes += entry.sizeBytes;
      }

      setState(() {
        _snapshot = _CacheSnapshot(info: info, bytesByKind: bytesByKind, pinnedBytes: pinnedBytes);
        _loading = false;
        _failed = false;
      });
    } catch (e, st) {
      talker.error('could not read the cache sizes', e, st);
      if (!mounted) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  Future<void> _changeLimit() async {
    final snapshot = _snapshot;
    if (snapshot == null) return;
    final l10n = AppLocalizations.of(context)!;

    final chosen = await showDialog<int>(context: context, builder: (_) => _LimitDialog(snapshot: snapshot));
    if (chosen == null || !mounted) return;

    setState(() => _saving = true);
    try {
      final cache = await AudioCacheService.instance.cache;
      await cache?.setLimit(chosen);
    } on CacheLimitException {
      NotificationService.showError(message: l10n.cache_limit_pinned_error(formatBytes(snapshot.pinnedBytes)));
    } catch (e, st) {
      talker.error('could not set the cache limit', e, st);
      NotificationService.showError(message: l10n.cache_limit_failed);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    await _refresh();
  }

  @override
  Widget build(BuildContext context) {
    if (!_available) return const SizedBox.shrink();

    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final snapshot = _snapshot;

    return SizedBox(
      width: double.infinity,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 12,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(l10n.cache_section_title, style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
              IconButton(
                tooltip: l10n.cache_refresh,
                icon: const Icon(Icons.refresh),
                onPressed: _loading
                    ? null
                    : () {
                        setState(() => _loading = true);
                        _refresh();
                      },
              ),
            ],
          ),
          if (snapshot != null)
            _buildBody(context, snapshot)
          else if (_failed)
            Text(l10n.cache_load_failed, style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.error))
          else
            const Center(child: CircularProgressIndicator()),
        ],
      ),
    );
  }

  Widget _buildBody(BuildContext context, _CacheSnapshot snapshot) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);

    final info = snapshot.info;
    final used = info.cacheUsedBytes;
    final limit = info.limitBytes; // null = no limit
    final left = limit == null ? null : math.max(0, limit - used);
    final usedFraction = limit == null || limit == 0 ? 0.0 : (used / limit).clamp(0.0, 1.0);

    final maxSettable = snapshot.maxSettable;
    final limitAboveBrowser = limit != null && maxSettable != null && limit > maxSettable;
    final limitShare = (limit == null || maxSettable == null) ? 0.0 : (maxSettable == 0 ? 1.0 : (limit / maxSettable).clamp(0.0, 1.0));

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: theme.colorScheme.surfaceContainerHighest, borderRadius: BorderRadius.circular(16)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 12,
        children: [
          // Used / left / total
          LinearProgressIndicator(
            value: usedFraction,
            minHeight: 12,
            borderRadius: BorderRadius.circular(6),
            semanticsLabel: l10n.cache_used,
            semanticsValue: '${(usedFraction * 100).round()}%',
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              _Stat(label: l10n.cache_used, value: formatBytes(used)),
              _Stat(label: l10n.cache_left, value: left == null ? '∞' : formatBytes(left), crossAxisAlignment: CrossAxisAlignment.center),
              _Stat(label: l10n.cache_limit, value: limit == null ? '∞' : formatBytes(limit), crossAxisAlignment: CrossAxisAlignment.end),
            ],
          ),

          // What the cache holds
          for (final kind in CacheKind.values)
            _KindRow(kind: kind, bytes: snapshot.bytesByKind[kind] ?? 0, base: limit ?? used),

          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: Button(type: ButtonType.outlined, label: l10n.cache_change_limit, isLoading: _saving, onPressed: _changeLimit),
          ),

          const Divider(height: 8),

          // What the browser allows
          Text(l10n.cache_browser_title, style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold)),
          if (maxSettable != null) ...[
            Text(l10n.cache_max_settable(formatBytes(maxSettable))),
            LinearProgressIndicator(
              value: limitShare,
              minHeight: 8,
              borderRadius: BorderRadius.circular(4),
              semanticsLabel: l10n.cache_limit,
              semanticsValue: '${(limitShare * 100).round()}%',
            ),
            Text(l10n.cache_limit_share((limitShare * 100).round()), style: muted),
            if (limitAboveBrowser)
              Text(l10n.cache_limit_above_browser, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error)),
          ] else
            Text(l10n.cache_browser_unknown(formatBytes(fallbackMaxLimitBytes))),
          Text(l10n.cache_estimates_note, style: muted),
        ],
      ),
    );
  }
}

class _Stat extends StatelessWidget {
  const _Stat({required this.label, required this.value, this.crossAxisAlignment = CrossAxisAlignment.start});

  final String label;
  final String value;
  final CrossAxisAlignment crossAxisAlignment;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: crossAxisAlignment,
      children: [
        Text(label, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
        Text(value, style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold)),
      ],
    );
  }
}

/// One line of the breakdown: icon, name, a bar relative to the whole cache limit, and the size.
class _KindRow extends StatelessWidget {
  const _KindRow({required this.kind, required this.bytes, required this.base});

  final CacheKind kind;
  final int bytes;

  /// What a full bar stands for.
  final int base;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final (icon, label) = switch (kind) {
      CacheKind.audio => (Icons.music_note_outlined, l10n.cache_kind_audio),
      CacheKind.image => (Icons.image_outlined, l10n.cache_kind_images),
      CacheKind.text => (Icons.notes_outlined, l10n.cache_kind_text),
    };
    final fraction = base == 0 ? 0.0 : (bytes / base).clamp(0.0, 1.0);

    return Row(
      spacing: 8,
      children: [
        Icon(icon, size: 20),
        Expanded(flex: 2, child: Text(label, overflow: TextOverflow.ellipsis)),
        Expanded(
          flex: 4,
          child: LinearProgressIndicator(value: fraction, minHeight: 6, borderRadius: BorderRadius.circular(3), semanticsLabel: label),
        ),
        Expanded(flex: 2, child: Text(formatBytes(bytes), textAlign: TextAlign.end)),
      ],
    );
  }
}

/// Picks a new limit with a slider that can only reach what the browser allows.
class _LimitDialog extends StatefulWidget {
  const _LimitDialog({required this.snapshot});

  final _CacheSnapshot snapshot;

  @override
  State<_LimitDialog> createState() => _LimitDialogState();
}

class _LimitDialogState extends State<_LimitDialog> {
  late final List<int> _choices;
  late int _index;

  @override
  void initState() {
    super.initState();
    final snapshot = widget.snapshot;

    // Never below the pinned entries (they cannot be evicted), never above what the browser lets the cache have.
    final min = math.max(minLimitBytes, snapshot.pinnedBytes);
    final max = math.max(snapshot.maxSettable ?? fallbackMaxLimitBytes, min);

    _choices = limitChoices(min: min, max: max);
    _index = nearestChoiceIndex(_choices, snapshot.info.limitBytes ?? max);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final chosen = _choices[_index];
    final shrinks = chosen < widget.snapshot.info.cacheUsedBytes;

    return AlertDialog(
      title: Text(l10n.cache_limit_dialog_title),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(formatBytes(chosen), style: theme.textTheme.headlineSmall),
            if (_choices.length > 1)
              Slider(
                value: _index.toDouble(),
                min: 0,
                max: (_choices.length - 1).toDouble(),
                divisions: _choices.length - 1,
                label: formatBytes(chosen),
                onChanged: (value) => setState(() => _index = value.round()),
              ),
            Text(
              l10n.cache_limit_dialog_range(formatBytes(_choices.first), formatBytes(_choices.last)),
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            if (shrinks) ...[
              const SizedBox(height: 12),
              Text(l10n.cache_limit_shrink_warning, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(l10n.cancel)),
        FilledButton(onPressed: () => Navigator.pop(context, chosen), child: Text(l10n.cache_set_limit)),
      ],
    );
  }
}
