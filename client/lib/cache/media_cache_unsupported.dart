import 'media_cache.dart';

/// Placeholder for platforms without an implementation yet. Add a native
/// (dart:io based) implementation of [MediaCache] here when the non-web
/// clients are built.
Future<MediaCache> openMediaCache({
  String name = 'media_cache',
  int? defaultLimitBytes,
}) {
  throw UnsupportedError('MediaCache is only implemented for the web so far.');
}
