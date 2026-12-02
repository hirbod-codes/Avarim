// cache_limits.dart
//
// The numbers behind the cache section of the settings page: formatting sizes and working out which limits the
// user may pick. Plain Dart (no Flutter), so it can be unit tested.

import 'dart:math' as math;

const int kib = 1024;
const int mib = 1024 * kib;
const int gib = 1024 * mib;

/// The smallest cache limit the settings page offers.
const int minLimitBytes = 128 * mib;

/// The largest limit offered when the browser does not tell how much storage the site may use.
const int fallbackMaxLimitBytes = 10 * gib;

/// "1.25 GB", "340 MB", ... (1 GB = 1024 MB, the same GB the default limit of "2 GB" is measured in).
String formatBytes(int bytes) {
  String trim(double v) => v >= 100 ? v.toStringAsFixed(0) : (v >= 10 ? v.toStringAsFixed(1) : v.toStringAsFixed(2));

  if (bytes >= gib) return '${trim(bytes / gib)} GB';
  if (bytes >= mib) return '${trim(bytes / mib)} MB';
  if (bytes >= kib) return '${trim(bytes / kib)} KB';
  return '$bytes B';
}

/// The most the browser lets the cache grow to: its quota for the site minus what the rest of the site uses.
///
/// [quota] and [usage] are the browser's (imprecise) numbers for the whole site, [cacheUsed] is the exact size of
/// the cache, which is part of [usage]. Null when the browser does not report a quota.
int? maxSettableLimit({required int? quota, required int? usage, required int cacheUsed}) {
  if (quota == null) return null;
  final others = usage == null ? 0 : math.max(0, usage - cacheUsed);
  return math.max(0, quota - others);
}

/// The sizes a slider can step through, from [min] (exactly) to [max] (exactly), in 256 MB steps for small ranges
/// and 1 GB steps for large ones. Always has at least one entry.
List<int> limitChoices({required int min, required int max}) {
  if (max <= min) return [min];

  final step = (max - min) <= 10 * gib ? 256 * mib : gib;
  final choices = <int>[min];
  for (var v = ((min ~/ step) + 1) * step; v < max; v += step) {
    choices.add(v);
  }
  choices.add(max);
  return choices;
}

/// Index of the entry in [choices] closest to [value].
int nearestChoiceIndex(List<int> choices, int value) {
  var best = 0;
  for (var i = 1; i < choices.length; i++) {
    if ((choices[i] - value).abs() < (choices[best] - value).abs()) best = i;
  }
  return best;
}
