// Web implementation of [MediaCache], backed by IndexedDB.
//
// Why IndexedDB only (and not Cache API / OPFS):
//  * it is available in every current browser and stores Blobs natively,
//  * metadata and payload can be written in ONE transaction, so eviction and
//    the new entry are atomic, even with several tabs open,
//  * it shares the origin quota with Cache API/OPFS, so nothing is lost.
//
// Layout (database `name`, version 1):
//   meta     keyPath "key"   -> small records (size, kind, mime, timestamps...)
//   data     out-of-line key -> Blob payload (text is stored as a Blob too, so
//                               every size is an exact byte count)
//   settings out-of-line key -> persisted settings (currently only the limit)
import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import 'media_cache.dart';

const _metaStore = 'meta';
const _dataStore = 'data';
const _settingsStore = 'settings';
const _limitKey = 'limitBytes';

/// Opens (creating if needed) the cache called [name].
///
/// [defaultLimitBytes] is only applied when no limit has been saved yet, so
/// a limit chosen later with `setLimit` survives app restarts.
Future<MediaCache> openMediaCache({
  String name = 'media_cache',
  int? defaultLimitBytes,
}) async {
  final cache = _WebMediaCache(name);
  await cache._open(defaultLimitBytes);
  return cache;
}

// ---------------------------------------------------------------------------
// Metadata record
// ---------------------------------------------------------------------------

class _Meta {
  _Meta({
    required this.key,
    required this.kind,
    required this.mimeType,
    required this.size,
    required this.createdAt,
    required this.lastAccessedAt,
    required this.pinned,
  });

  final String key;
  final CacheKind kind;
  final String mimeType;
  final int size;
  final int createdAt;
  final int lastAccessedAt;
  final bool pinned;

  factory _Meta.fromJs(JSAny? js) {
    final m = (js.dartify() as Map).cast<String, Object?>();
    return _Meta(
      key: m['key'] as String,
      kind: CacheKind.values.byName(m['kind'] as String),
      mimeType: m['mimeType'] as String,
      size: (m['size'] as num).toInt(),
      createdAt: (m['createdAt'] as num).toInt(),
      lastAccessedAt: (m['lastAccessedAt'] as num).toInt(),
      pinned: m['pinned'] as bool,
    );
  }

  JSAny toJs() => <String, Object?>{
    'key': key,
    'kind': kind.name,
    'mimeType': mimeType,
    'size': size,
    'createdAt': createdAt,
    'lastAccessedAt': lastAccessedAt,
    'pinned': pinned,
  }.jsify()!;

  CacheEntryInfo toInfo() => CacheEntryInfo(
    key: key,
    kind: kind,
    mimeType: mimeType,
    sizeBytes: size,
    createdAt: DateTime.fromMillisecondsSinceEpoch(createdAt),
    lastAccessedAt: DateTime.fromMillisecondsSinceEpoch(lastAccessedAt),
    pinned: pinned,
  );
}

List<_Meta> _readMetaList(JSAny? result) {
  final array = (result as JSArray<JSAny?>).toDart;
  return [for (final r in array) _Meta.fromJs(r)];
}

/// Unpinned entries, least recently used first.
List<_Meta> _evictionOrder(List<_Meta> records, {String? except}) {
  return records.where((r) => !r.pinned && r.key != except).toList()
    ..sort((a, b) => a.lastAccessedAt.compareTo(b.lastAccessedAt));
}

// ---------------------------------------------------------------------------
// IndexedDB plumbing
// ---------------------------------------------------------------------------

CacheException _mapError(web.DOMException? e) {
  final name = e?.name;
  final message = e?.message ?? 'unknown IndexedDB error';
  if (name == 'QuotaExceededError') {
    return CacheQuotaException('Browser storage quota exceeded: $message');
  }
  return CacheException('${name ?? 'Error'}: $message');
}

Future<web.IDBDatabase> _openDb(String name) {
  final completer = Completer<web.IDBDatabase>();
  try {
    if (web.window.getProperty<JSAny?>('indexedDB'.toJS) == null) {
      throw CacheUnavailableException('IndexedDB is not available.');
    }
    final request = web.window.indexedDB.open(name, 1);
    request.addEventListener(
      'upgradeneeded',
      ((web.Event _) {
        final db = request.result as web.IDBDatabase;
        db.createObjectStore(
          _metaStore,
          web.IDBObjectStoreParameters(keyPath: 'key'.toJS),
        );
        db.createObjectStore(_dataStore);
        db.createObjectStore(_settingsStore);
      }).toJS,
    );
    request.addEventListener(
      'success',
      ((web.Event _) {
        final db = request.result as web.IDBDatabase;
        // Let a future schema upgrade in another tab proceed.
        db.addEventListener(
          'versionchange',
          ((web.Event _) => db.close()).toJS,
        );
        completer.complete(db);
      }).toJS,
    );
    request.addEventListener(
      'error',
      ((web.Event _) {
        completer.completeError(
          CacheUnavailableException(
            'Could not open IndexedDB: ${request.error?.message}',
          ),
        );
      }).toJS,
    );
    request.addEventListener(
      'blocked',
      ((web.Event _) {
        if (!completer.isCompleted) {
          completer.completeError(
            CacheUnavailableException(
              'Opening IndexedDB was blocked by another tab.',
            ),
          );
        }
      }).toJS,
    );
  } on CacheException catch (e) {
    completer.completeError(e);
  } catch (e) {
    // Some browsers throw synchronously (e.g. SecurityError when storage is
    // disabled).
    completer.completeError(
      CacheUnavailableException('Could not open IndexedDB: $e'),
    );
  }
  return completer.future;
}

/// Completes with the request's result.
Future<JSAny?> _request(web.IDBRequest request) {
  final completer = Completer<JSAny?>();
  request.addEventListener(
    'success',
    ((web.Event _) => completer.complete(request.result)).toJS,
  );
  request.addEventListener(
    'error',
    ((web.Event _) => completer.completeError(_mapError(request.error))).toJS,
  );
  return completer.future;
}

/// Completes when the transaction commits, fails if it aborts. Always call
/// this right after creating the transaction and always await the result.
Future<void> _complete(web.IDBTransaction tx) {
  final completer = Completer<void>();
  tx.addEventListener(
    'complete',
    ((web.Event _) {
      if (!completer.isCompleted) completer.complete();
    }).toJS,
  );
  tx.addEventListener(
    'abort',
    ((web.Event _) {
      if (!completer.isCompleted) completer.completeError(_mapError(tx.error));
    }).toJS,
  );
  return completer.future;
}

int? _toInt(JSAny? value) =>
    value.isA<JSNumber>() ? (value as JSNumber).toDartDouble.floor() : null;

// ---------------------------------------------------------------------------
// Implementation
// ---------------------------------------------------------------------------

class _WebMediaCache implements MediaCache {
  _WebMediaCache(this._name);

  final String _name;
  late final web.IDBDatabase _db;
  int? _limit;
  final Map<String, Future<CacheEntryInfo>> _inflight = {};

  Future<void> _open(int? defaultLimit) async {
    _db = await _openDb(_name);
    final stored = await _request(
      _tx([_settingsStore]).objectStore(_settingsStore).get(_limitKey.toJS),
    );
    _limit = _toInt(stored);
    if (_limit == null && defaultLimit != null) {
      await setLimit(defaultLimit);
    }
  }

  web.IDBTransaction _tx(List<String> stores, {bool write = false}) =>
      _db.transaction(
        stores.map((s) => s.toJS).toList().toJS,
        write ? 'readwrite' : 'readonly',
      );

  @override
  void close() => _db.close();

  @override
  int? get limitBytes => _limit;

  // ---- storing ----------------------------------------------------------

  @override
  Future<void> putText(
    String key,
    String text, {
    String mimeType = 'text/plain;charset=utf-8',
    bool pinned = false,
  }) async {
    final blob = web.Blob(
      <JSAny>[text.toJS].toJS,
      web.BlobPropertyBag(type: mimeType),
    );
    await _store(key, CacheKind.text, mimeType, blob, pinned);
  }

  @override
  Future<void> putBytes(
    String key,
    Uint8List bytes, {
    required CacheKind kind,
    required String mimeType,
    bool pinned = false,
  }) async {
    final blob = web.Blob(
      <JSAny>[bytes.toJS].toJS,
      web.BlobPropertyBag(type: mimeType),
    );
    await _store(key, kind, mimeType, blob, pinned);
  }

  @override
  Future<CacheEntryInfo> download(
    Uri url, {
    required CacheKind kind,
    String? key,
    String? mimeType,
    Map<String, String>? headers,
    bool pinned = false,
  }) {
    final k = key ?? url.toString();
    final running = _inflight[k];
    if (running != null) return running;
    final future = _download(url, kind, k, mimeType, headers, pinned)
        .whenComplete(() {
          // Block body on purpose: `remove` returns the very future we are
          // completing, and returning it here would make it wait on itself.
          _inflight.remove(k);
        });
    _inflight[k] = future;
    return future;
  }

  Future<CacheEntryInfo> _download(
    Uri url,
    CacheKind kind,
    String key,
    String? mimeType,
    Map<String, String>? headers,
    bool pinned,
  ) async {
    try {
      final init = headers == null
          ? web.RequestInit(method: 'GET')
          : web.RequestInit(
              method: 'GET',
              headers: headers.jsify()! as JSObject,
            );
      final response = await web.window.fetch(url.toString().toJS, init).toDart;
      if (!response.ok) {
        throw CacheException('HTTP ${response.status} while downloading $url');
      }
      var blob = await response.blob().toDart;
      var type = mimeType ?? blob.type;
      if (type.isEmpty) {
        type =
            response.headers.get('content-type') ?? 'application/octet-stream';
      }
      if (type != blob.type) blob = blob.slice(0, blob.size, type);
      return await _store(key, kind, type, blob, pinned);
    } on CacheException {
      rethrow;
    } catch (e) {
      // fetch() rejects with a TypeError on network/CORS failures.
      throw CacheException('Download failed for $url: $e');
    }
  }

  /// Writes the entry, evicting least-recently-used unpinned entries first so
  /// that the configured limit is respected. If the browser still reports a
  /// quota error, evicts progressively more and retries a few times.
  Future<CacheEntryInfo> _store(
    String key,
    CacheKind kind,
    String mimeType,
    web.Blob blob,
    bool pinned,
  ) async {
    if (key.isEmpty) throw ArgumentError.value(key, 'key', 'must not be empty');
    final size = blob.size;
    final limit = _limit;
    if (limit != null && size > limit) {
      throw CacheLimitException(
        'Entry "$key" ($size bytes) is larger than the cache limit ($limit bytes).',
      );
    }
    for (var attempt = 0; ; attempt++) {
      try {
        final meta = await _storeOnce(
          key,
          kind,
          mimeType,
          blob,
          pinned,
          mustFree: attempt * math.max(size, 1),
        );
        return meta.toInfo();
      } on CacheQuotaException {
        if (attempt >= 3) rethrow;
      }
    }
  }

  Future<_Meta> _storeOnce(
    String key,
    CacheKind kind,
    String mimeType,
    web.Blob blob,
    bool pinned, {
    required int mustFree,
  }) async {
    final size = blob.size;
    final tx = _tx([_metaStore, _dataStore], write: true);
    final done = _complete(tx);
    final meta = tx.objectStore(_metaStore);
    final data = tx.objectStore(_dataStore);
    Object? failure;
    _Meta? stored;

    final all = meta.getAll();
    all.addEventListener(
      'success',
      ((web.Event _) {
        final records = _readMetaList(all.result);
        var used = 0;
        _Meta? existing;
        for (final r in records) {
          if (r.key == key) {
            existing = r;
          } else {
            used += r.size;
          }
        }
        final limit = _limit;
        final needForLimit = limit == null ? 0 : used + size - limit;
        final need = math.max(needForLimit, mustFree);

        final victims = <_Meta>[];
        var freed = 0;
        if (need > 0) {
          for (final candidate in _evictionOrder(records, except: key)) {
            if (freed >= need) break;
            victims.add(candidate);
            freed += candidate.size;
          }
        }
        if (freed < needForLimit) {
          failure = CacheLimitException(
            'Not enough room for "$key" ($size bytes): the limit is $limit bytes '
            'and the remaining entries are pinned.',
          );
          tx.abort();
          return;
        }
        if (freed < mustFree) {
          failure = CacheQuotaException(
            'Browser storage is full and nothing more can be evicted.',
          );
          tx.abort();
          return;
        }

        for (final v in victims) {
          meta.delete(v.key.toJS);
          data.delete(v.key.toJS);
        }
        final now = DateTime.now().millisecondsSinceEpoch;
        stored = _Meta(
          key: key,
          kind: kind,
          mimeType: mimeType,
          size: size,
          createdAt: existing?.createdAt ?? now,
          lastAccessedAt: now,
          pinned: pinned,
        );
        data.put(blob, key.toJS);
        meta.put(stored!.toJs());
      }).toJS,
    );

    try {
      await done;
    } catch (e) {
      throw failure ?? e;
    }
    return stored!;
  }

  // ---- reading ----------------------------------------------------------

  Future<({_Meta meta, web.Blob blob})?> _read(String key) async {
    final tx = _tx([_metaStore, _dataStore]);
    final metaRequest = tx.objectStore(_metaStore).get(key.toJS);
    final dataRequest = tx.objectStore(_dataStore).get(key.toJS);
    final results = await Future.wait([
      _request(metaRequest),
      _request(dataRequest),
    ]);
    final metaJs = results[0];
    final blobJs = results[1];
    if (metaJs == null || blobJs == null || !blobJs.isA<web.Blob>()) {
      return null;
    }
    _touch(key);
    return (meta: _Meta.fromJs(metaJs), blob: blobJs as web.Blob);
  }

  /// Marks the entry as recently used. Fire-and-forget on purpose.
  void _touch(String key) {
    try {
      final tx = _tx([_metaStore], write: true);
      final store = tx.objectStore(_metaStore);
      final request = store.get(key.toJS);
      request.addEventListener(
        'success',
        ((web.Event _) {
          final current = request.result;
          if (current == null) return;
          (current as JSObject)['lastAccessedAt'] =
              DateTime.now().millisecondsSinceEpoch.toJS;
          store.put(current);
        }).toJS,
      );
    } catch (_) {
      // Best effort only.
    }
  }

  @override
  Future<bool> contains(String key) async =>
      await _request(_tx([_metaStore]).objectStore(_metaStore).get(key.toJS)) !=
      null;

  @override
  Future<String?> getText(String key) async {
    final entry = await _read(key);
    if (entry == null) return null;
    return (await entry.blob.text().toDart).toDart;
  }

  @override
  Future<Uint8List?> getBytes(String key) async {
    final entry = await _read(key);
    if (entry == null) return null;
    final buffer = await entry.blob.arrayBuffer().toDart;
    return buffer.toDart.asUint8List();
  }

  @override
  Future<CachedResource?> open(String key) async {
    final entry = await _read(key);
    if (entry == null) return null;
    final url = web.URL.createObjectURL(entry.blob);
    return CachedResource(
      url: url,
      mimeType: entry.meta.mimeType,
      sizeBytes: entry.meta.size,
      onRelease: () => web.URL.revokeObjectURL(url),
    );
  }

  @override
  Future<CacheEntryInfo?> info(String key) async {
    final js = await _request(
      _tx([_metaStore]).objectStore(_metaStore).get(key.toJS),
    );
    return js == null ? null : _Meta.fromJs(js).toInfo();
  }

  Future<List<_Meta>> _allMeta() async {
    final result = await _request(
      _tx([_metaStore]).objectStore(_metaStore).getAll(),
    );
    return _readMetaList(result);
  }

  @override
  Future<List<CacheEntryInfo>> list({CacheKind? kind}) async {
    final records = await _allMeta();
    return [
      for (final r in records)
        if (kind == null || r.kind == kind) r.toInfo(),
    ]..sort((a, b) => b.lastAccessedAt.compareTo(a.lastAccessedAt));
  }

  // ---- managing ---------------------------------------------------------

  @override
  Future<void> setPinned(String key, bool pinned) async {
    final tx = _tx([_metaStore], write: true);
    final done = _complete(tx);
    final store = tx.objectStore(_metaStore);
    final request = store.get(key.toJS);
    request.addEventListener(
      'success',
      ((web.Event _) {
        final current = request.result;
        if (current == null) return;
        (current as JSObject)['pinned'] = pinned.toJS;
        store.put(current);
      }).toJS,
    );
    await done;
  }

  @override
  Future<bool> remove(String key) async {
    final tx = _tx([_metaStore, _dataStore], write: true);
    final done = _complete(tx);
    final meta = tx.objectStore(_metaStore);
    final data = tx.objectStore(_dataStore);
    var existed = false;
    final lookup = meta.get(key.toJS);
    lookup.addEventListener(
      'success',
      ((web.Event _) {
        existed = lookup.result != null;
        if (!existed) return;
        meta.delete(key.toJS);
        data.delete(key.toJS);
      }).toJS,
    );
    await done;
    return existed;
  }

  @override
  Future<void> clear({bool keepPinned = false}) async {
    final tx = _tx([_metaStore, _dataStore], write: true);
    final done = _complete(tx);
    final meta = tx.objectStore(_metaStore);
    final data = tx.objectStore(_dataStore);
    if (!keepPinned) {
      meta.clear();
      data.clear();
    } else {
      final all = meta.getAll();
      all.addEventListener(
        'success',
        ((web.Event _) {
          for (final r in _readMetaList(all.result)) {
            if (r.pinned) continue;
            meta.delete(r.key.toJS);
            data.delete(r.key.toJS);
          }
        }).toJS,
      );
    }
    await done;
  }

  // ---- storage numbers and limits ----------------------------------------

  Future<({int? quota, int? usage})> _estimate() async {
    try {
      final navigator = web.window.navigator;
      if (!navigator.has('storage')) return (quota: null, usage: null);
      final storage = navigator.storage;
      if (!storage.has('estimate')) return (quota: null, usage: null);
      final estimate = await storage.estimate().toDart;
      return (
        quota: _toInt(estimate['quota']),
        usage: _toInt(estimate['usage']),
      );
    } catch (_) {
      return (quota: null, usage: null);
    }
  }

  Future<bool?> _persisted() async {
    try {
      final navigator = web.window.navigator;
      if (!navigator.has('storage')) return null;
      final storage = navigator.storage;
      if (!storage.has('persisted')) return null;
      return (await storage.persisted().toDart).toDart;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> requestPersistence() async {
    try {
      final navigator = web.window.navigator;
      if (!navigator.has('storage')) return false;
      final storage = navigator.storage;
      if (!storage.has('persist')) return false;
      return (await storage.persist().toDart).toDart;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<StorageInfo> getStorageInfo() async {
    final records = await _allMeta();
    final estimate = await _estimate();
    return StorageInfo(
      quotaBytes: estimate.quota,
      usageBytes: estimate.usage,
      cacheUsedBytes: records.fold<int>(0, (sum, r) => sum + r.size),
      entryCount: records.length,
      limitBytes: _limit,
      persisted: await _persisted(),
    );
  }

  @override
  Future<void> setLimit(int? bytes) async {
    if (bytes != null && bytes < 0) {
      throw ArgumentError.value(bytes, 'bytes', 'must not be negative');
    }
    final tx = _tx([_metaStore, _dataStore, _settingsStore], write: true);
    final done = _complete(tx);
    final meta = tx.objectStore(_metaStore);
    final data = tx.objectStore(_dataStore);
    final settings = tx.objectStore(_settingsStore);
    Object? failure;

    final all = meta.getAll();
    all.addEventListener(
      'success',
      ((web.Event _) {
        final records = _readMetaList(all.result);
        final victims = <_Meta>[];
        if (bytes != null) {
          final pinnedBytes = records
              .where((r) => r.pinned)
              .fold<int>(0, (s, r) => s + r.size);
          if (pinnedBytes > bytes) {
            failure = CacheLimitException(
              'Pinned entries alone use $pinnedBytes bytes, more than the '
              'requested limit of $bytes bytes.',
            );
            tx.abort();
            return;
          }
          var used = records.fold<int>(0, (s, r) => s + r.size);
          for (final candidate in _evictionOrder(records)) {
            if (used <= bytes) break;
            victims.add(candidate);
            used -= candidate.size;
          }
        }
        for (final v in victims) {
          meta.delete(v.key.toJS);
          data.delete(v.key.toJS);
        }
        if (bytes == null) {
          settings.delete(_limitKey.toJS);
        } else {
          settings.put(bytes.toJS, _limitKey.toJS);
        }
      }).toJS,
    );

    try {
      await done;
    } catch (e) {
      throw failure ?? e;
    }
    _limit = bytes;
  }

  @override
  Future<int> setLimitToQuotaFraction(double fraction) async {
    if (!(fraction > 0 && fraction <= 1)) {
      throw ArgumentError.value(fraction, 'fraction', 'must be in (0, 1]');
    }
    final quota = (await _estimate()).quota;
    if (quota == null) {
      throw CacheUnavailableException(
        'This browser does not report a storage quota.',
      );
    }
    final bytes = (quota * fraction).floor();
    await setLimit(bytes);
    return bytes;
  }
}
