import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Read-only offline copies of API responses (GET requests), kept in the app's
/// private storage so screens already opened can still be shown without a
/// connection. Cleared on sign-out and when the session expires.
class OfflineCache {
  OfflineCache._();

  /// When the last response came from the saved copy (null when live).
  static final ValueNotifier<DateTime?> servedFromCache =
      ValueNotifier<DateTime?>(null);

  /// Off under `flutter test` (file access stalls widget tests' fake clock);
  /// tests that cover the cache switch it on.
  static bool enabled = kIsWeb || !Platform.environment.containsKey('FLUTTER_TEST');

  /// Overridable in tests.
  @visibleForTesting
  static Future<Directory?> Function() directoryProvider = _defaultDirectory;

  static Future<Directory?> _defaultDirectory() async {
    if (kIsWeb || !enabled) return null;
    try {
      final base = await getApplicationSupportDirectory();
      final dir = Directory('${base.path}/offline_cache');
      if (!await dir.exists()) await dir.create(recursive: true);
      return dir;
    } on Object {
      return null;
    }
  }

  /// Whether a request may be cached: reads only, never sign-in or tokens.
  static bool cacheable(String method, Uri url) =>
      enabled &&
      method == 'GET' &&
      !url.path.contains('/auth/') &&
      !url.path.contains('/download') &&
      !url.path.endsWith('.pdf');

  static String _key(Uri url) {
    // FNV-1a 64-bit: a stable file name for the URL (no crypto package needed).
    var hash = 0xcbf29ce484222325;
    for (final byte in utf8.encode(url.toString())) {
      hash ^= byte;
      hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
    }
    return hash.toUnsigned(64).toRadixString(16);
  }

  static Future<void> save(Uri url, List<int> body) async {
    try {
      final dir = await directoryProvider();
      if (dir == null) return;
      await File('${dir.path}/${_key(url)}.json').writeAsBytes(body, flush: true);
    } on Object {
      // Caching is best effort.
    }
  }

  /// The saved body and when it was saved, or null.
  static Future<({List<int> body, DateTime savedAt})?> load(Uri url) async {
    try {
      final dir = await directoryProvider();
      if (dir == null) return null;
      final file = File('${dir.path}/${_key(url)}.json');
      if (!await file.exists()) return null;
      return (body: await file.readAsBytes(), savedAt: await file.lastModified());
    } on Object {
      return null;
    }
  }

  static Future<bool> hasData() async {
    try {
      final dir = await directoryProvider();
      if (dir == null || !await dir.exists()) return false;
      return await dir.list().any((entry) => entry.path.endsWith('.json'));
    } on Object {
      return false;
    }
  }

  static Future<void> clear() async {
    servedFromCache.value = null;
    try {
      final dir = await directoryProvider();
      if (dir != null && await dir.exists()) await dir.delete(recursive: true);
    } on Object {
      // Nothing to clear.
    }
  }
}
