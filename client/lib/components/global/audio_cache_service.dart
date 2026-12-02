// audio_cache_service.dart
//
// The player's view of the browser cache (lib/cache): "give me this audio / cover art from the cache if it is
// there, and fill the cache while it plays otherwise".
//
// Everything here is best effort. When the cache is not available (native platforms have no implementation yet,
// or the browser blocks IndexedDB) every method quietly answers "not cached", so callers just carry on and
// download like before.
//
// What is cached
//  - audio: the web-compatible copy (/api/audio/file/web/<id>), under the key `audio:web:<id>`. An audio's file
//    never changes (a new upload is a new audio id), so these entries never go stale.
//  - cover art: under `cover:<id>`. The cover CAN change (PUT /api/audio/coverArt/:id), so entries older than
//    [coverArtMaxAge] are fetched again, and [forgetCoverArt] drops one right away (call it after replacing a cover).

import 'dart:async';
import 'dart:typed_data';

import 'package:avarim/cache/cache.dart';
import 'package:avarim/lib/talker.dart';

class AudioCacheService {
  AudioCacheService({
    this.cacheName = 'avarim_media',
    this.defaultLimitBytes = 2 * 1024 * 1024 * 1024,
    this.cacheWhilePlaying = true,
    this.coverArtMaxAge = const Duration(days: 7),
  });

  /// The one the app uses.
  static final AudioCacheService instance = AudioCacheService();

  /// IndexedDB database name.
  final String cacheName;

  /// Size limit of the whole cache, used until the user (or the app) saves another one with
  /// `cache.setLimit(...)`. Least recently played audio is evicted first.
  final int defaultLimitBytes;

  /// true: a track that is streamed from the server is also downloaded into the cache once it starts playing,
  /// so the next play is local (costs a second download of that file). false: the cache is only read.
  final bool cacheWhilePlaying;

  /// How long a cached cover is trusted.
  final Duration coverArtMaxAge;

  Future<MediaCache?>? _opening;

  /// The underlying cache (for a settings screen: usage, limit, clear...). null when it is not available.
  Future<MediaCache?> get cache => _opening ??= _open();

  Future<MediaCache?> _open() async {
    try {
      return await openMediaCache(name: cacheName, defaultLimitBytes: defaultLimitBytes);
    } on UnsupportedError {
      return null; // no implementation for this platform yet
    } catch (e, st) {
      talker.warning('the audio cache is not available, playing without it', e, st);
      return null;
    }
  }

  static String _audioKey(String audioId) => 'audio:web:$audioId';
  static String _coverKey(String audioId) => 'cover:$audioId';

  // ---- audio ------------------------------------------------------------------

  /// The cached audio as a URL the player can open, or null when it is not cached. The caller owns the result and
  /// must call `release()` once the player no longer needs it.
  Future<CachedResource?> openAudio(String audioId) async {
    try {
      final c = await cache;
      return c == null ? null : await c.open(_audioKey(audioId));
    } catch (e, st) {
      talker.warning('could not read $audioId from the cache', e, st);
      return null;
    }
  }

  /// Downloads [url] into the cache in the background (does nothing if it is already there, if the cache is not
  /// available, or when [cacheWhilePlaying] is off). Never throws.
  void storeAudio(String audioId, String url) {
    if (!cacheWhilePlaying) return;
    unawaited(_storeAudio(audioId, url));
  }

  Future<void> _storeAudio(String audioId, String url) async {
    try {
      final c = await cache;
      if (c == null) return;
      final key = _audioKey(audioId);
      if (await c.contains(key)) return;
      await c.download(Uri.parse(url), kind: CacheKind.audio, key: key);
    } on CacheLimitException {
      // Bigger than the whole cache limit: just not cached.
    } catch (e, st) {
      // Typically the server sends no CORS headers for fetch(): playback is unaffected.
      talker.warning('could not cache $audioId', e, st);
    }
  }

  Future<void> forgetAudio(String audioId) async {
    try {
      await (await cache)?.remove(_audioKey(audioId));
    } catch (_) {}
  }

  // ---- cover art ----------------------------------------------------------------

  /// The cover art's bytes: from the cache, or downloaded from [url] with [headers] (and cached). null when there
  /// is no cover or the cache is not available, in which case the caller should load the image the normal way.
  Future<Uint8List?> coverArt(String audioId, String url, Map<String, String> headers) async {
    try {
      final c = await cache;
      if (c == null) return null;

      final key = _coverKey(audioId);
      final info = await c.info(key);
      if (info != null) {
        if (DateTime.now().difference(info.createdAt) <= coverArtMaxAge) {
          final bytes = await c.getBytes(key);
          if (bytes != null) return bytes;
        }
        // Too old (it may have been replaced): fetch it again. Removed first because an overwrite keeps the old age.
        await c.remove(key);
      }

      await c.download(Uri.parse(url), kind: CacheKind.image, key: key, headers: headers);
      return await c.getBytes(key);
    } catch (e, st) {
      // No cover art (404) lands here too.
      talker.warning('no cached cover art for $audioId', e, st);
      return null;
    }
  }

  /// Call after the cover of [audioId] was replaced, so the next view fetches the new one.
  Future<void> forgetCoverArt(String audioId) async {
    try {
      await (await cache)?.remove(_coverKey(audioId));
    } catch (_) {}
  }
}
