# Browser cache API (client/lib/cache)

## Setup
Add `package:web` to the client pubspec.yaml (it is used directly now):

    dependencies:
      web: ^1.1.0

Then import the barrel file. It picks the web implementation on web and a
placeholder that throws UnsupportedError everywhere else:

    import "package:avarim/cache/cache.dart";

Replace media_cache_unsupported.dart with a dart:io based implementation of
MediaCache when the native clients are built; nothing else needs to change.

## Usage
    final cache = await openMediaCache(
      name: "avarim_media",
      defaultLimitBytes: 2 * 1024 * 1024 * 1024, // only used until a limit is saved
    );

    await cache.requestPersistence();            // ask the browser not to evict us

    final s = await cache.getStorageInfo();      // quotaBytes, usageBytes,
                                                 // availableBytes, cacheUsedBytes,
                                                 // limitBytes, persisted
    await cache.setLimit(3 * 1024 * 1024 * 1024);
    await cache.setLimitToQuotaFraction(0.25);   // 25% of the browser quota

    await cache.putText("search:rock", jsonString, mimeType: "application/json");
    await cache.download(Uri.parse(webUrl), kind: CacheKind.audio, key: "audio:$id");
    await cache.putBytes("cover:$id", bytes, kind: CacheKind.image, mimeType: "image/jpeg");

    final res = await cache.open("audio:$id");   // res.url is a blob: URL
    // ... feed res.url to the audio element / Image.network ...
    res?.release();                              // when done with it

    await cache.setPinned("audio:$id", true);    // offline downloads: never evicted

## Behaviour
* The limit counts only this cache own bytes. When a write would exceed it,
  least-recently-used unpinned entries are evicted in the same IndexedDB
  transaction as the write. If that is not enough: CacheLimitException.
* Lowering the limit evicts immediately. If pinned entries alone exceed the new
  limit, setLimit throws and changes nothing.
* If the browser itself rejects a write (quota), the cache evicts progressively
  more and retries up to 3 times, then throws CacheQuotaException.
* quotaBytes / usageBytes are browser estimates for the whole origin, are
  deliberately imprecise, and are null when the browser does not expose them.
* Cross-origin downloads (S3) need CORS headers on the bucket.
