import 'dart:typed_data';

/// What kind of payload an entry holds. Only used for bookkeeping/filtering.
enum CacheKind { text, audio, image }

/// Public description of one cached entry (never contains the payload).
class CacheEntryInfo {
  const CacheEntryInfo({
    required this.key,
    required this.kind,
    required this.mimeType,
    required this.sizeBytes,
    required this.createdAt,
    required this.lastAccessedAt,
    required this.pinned,
  });

  final String key;
  final CacheKind kind;
  final String mimeType;
  final int sizeBytes;
  final DateTime createdAt;
  final DateTime lastAccessedAt;

  /// Pinned entries are never evicted automatically (use for "downloaded for
  /// offline" items).
  final bool pinned;

  @override
  String toString() =>
      'CacheEntryInfo($key, ${kind.name}, $mimeType, $sizeBytes B, pinned: $pinned)';
}

/// Snapshot of storage numbers.
///
/// [quotaBytes] / [usageBytes] come from the browser (`navigator.storage
/// .estimate()`), cover the whole origin (not just this cache), are
/// deliberately imprecise, and are `null` when the browser does not expose
/// them. [cacheUsedBytes] is exact.
class StorageInfo {
  const StorageInfo({
    required this.quotaBytes,
    required this.usageBytes,
    required this.cacheUsedBytes,
    required this.entryCount,
    required this.limitBytes,
    required this.persisted,
  });

  /// Maximum storage the browser will give this origin, if known.
  final int? quotaBytes;

  /// Storage the whole origin currently uses (all APIs), if known.
  final int? usageBytes;

  /// Exact total size of the entries in this cache.
  final int cacheUsedBytes;
  final int entryCount;

  /// The limit set with `setLimit`, or `null` for "no app-level limit".
  final int? limitBytes;

  /// Whether the browser promised not to evict the origin's data under
  /// storage pressure. `null` if the browser cannot tell.
  final bool? persisted;

  /// `quotaBytes - usageBytes`, if both are known.
  int? get availableBytes {
    final q = quotaBytes;
    final u = usageBytes;
    if (q == null || u == null) return null;
    return q > u ? q - u : 0;
  }

  @override
  String toString() =>
      'StorageInfo(quota: $quotaBytes, usage: $usageBytes, available: '
      '$availableBytes, cache: $cacheUsedBytes in $entryCount entries, '
      'limit: $limitBytes, persisted: $persisted)';
}

/// A cached payload exposed as a URL that can be handed to an `<audio>`
/// element, `Image.network`, your Web Audio engine, etc.
///
/// On web the URL is a `blob:` URL. Call [release] when you no longer need
/// it, otherwise the browser keeps the blob alive.
class CachedResource {
  CachedResource({
    required this.url,
    required this.mimeType,
    required this.sizeBytes,
    required void Function() onRelease,
  }) : _onRelease = onRelease;

  final String url;
  final String mimeType;
  final int sizeBytes;
  final void Function() _onRelease;
  bool _released = false;

  void release() {
    if (_released) return;
    _released = true;
    _onRelease();
  }
}

class CacheException implements Exception {
  CacheException(this.message);
  final String message;
  @override
  String toString() => 'CacheException: $message';
}

/// The entry cannot fit under the configured limit, even after evicting every
/// unpinned entry.
class CacheLimitException extends CacheException {
  CacheLimitException(super.message);
  @override
  String toString() => 'CacheLimitException: $message';
}

/// The browser refused the write because the origin's quota (or the device's
/// disk) is exhausted, and evicting unpinned entries did not help.
class CacheQuotaException extends CacheException {
  CacheQuotaException(super.message);
  @override
  String toString() => 'CacheQuotaException: $message';
}

/// The storage backend is not available (IndexedDB blocked, some private
/// browsing modes, unsupported platform, ...).
class CacheUnavailableException extends CacheException {
  CacheUnavailableException(super.message);
  @override
  String toString() => 'CacheUnavailableException: $message';
}

/// Platform-independent cache API. The web implementation lives in
/// `media_cache_web.dart`; a native one can implement the same interface later.
abstract interface class MediaCache {
  // ---- storing ----------------------------------------------------------

  /// Stores [text]. Replaces any existing entry with the same [key].
  Future<void> putText(
    String key,
    String text, {
    String mimeType = 'text/plain;charset=utf-8',
    bool pinned = false,
  });

  /// Stores raw bytes (audio, image, anything binary).
  Future<void> putBytes(
    String key,
    Uint8List bytes, {
    required CacheKind kind,
    required String mimeType,
    bool pinned = false,
  });

  /// Downloads [url] and stores the response body. [key] defaults to the URL.
  /// Concurrent calls for the same key share one download. Cross-origin URLs
  /// (e.g. S3) need CORS headers.
  Future<CacheEntryInfo> download(
    Uri url, {
    required CacheKind kind,
    String? key,
    String? mimeType,
    Map<String, String>? headers,
    bool pinned = false,
  });

  // ---- reading ----------------------------------------------------------

  Future<bool> contains(String key);
  Future<String?> getText(String key);
  Future<Uint8List?> getBytes(String key);

  /// Returns a URL for the payload, or `null` if it is not cached. Prefer this
  /// over [getBytes] for audio and images: it avoids copying the data into
  /// Dart memory.
  Future<CachedResource?> open(String key);

  Future<CacheEntryInfo?> info(String key);
  Future<List<CacheEntryInfo>> list({CacheKind? kind});

  // ---- managing ---------------------------------------------------------

  Future<void> setPinned(String key, bool pinned);
  Future<bool> remove(String key);
  Future<void> clear({bool keepPinned = false});

  // ---- storage numbers and limits ----------------------------------------

  /// Quota/usage as reported by the browser plus exact numbers for this cache.
  Future<StorageInfo> getStorageInfo();

  /// The current app-level limit in bytes, `null` when unlimited.
  int? get limitBytes;

  /// Sets the maximum total size of the cache (`null` removes the limit). The
  /// value is persisted. If the cache is already larger, least-recently-used
  /// unpinned entries are evicted immediately. Throws [CacheLimitException]
  /// (changing nothing) if pinned entries alone exceed [bytes].
  Future<void> setLimit(int? bytes);

  /// Sets the limit to [fraction] (0 < fraction <= 1) of the browser's quota
  /// and returns the resulting byte limit. Throws [CacheUnavailableException]
  /// if the browser does not report a quota.
  Future<int> setLimitToQuotaFraction(double fraction);

  /// Asks the browser not to evict this origin's data under storage pressure.
  /// Returns whether it was granted (browsers may decide silently or prompt).
  Future<bool> requestPersistence();

  /// Releases the underlying database connection.
  void close();
}
