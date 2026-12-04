import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'wound_image_disk_cache.dart';

/// Disk-backed LRU + TTL cache stored inside the app's private temporary cache
/// directory so wound photos never appear in public galleries and avoid
/// redundant cellular downloads on mobile devices.
class FileWoundImageDiskCache implements WoundImageDiskCache {
  FileWoundImageDiskCache({
    this.maxEntries = 120,
    this.maxBytes = 80 * 1024 * 1024,
    this.maxAge = const Duration(days: 7),
    this.rootDirectoryProvider,
    this.nowProvider,
  }) : assert(maxEntries > 0),
       assert(maxBytes > 0);

  final int maxEntries;
  final int maxBytes;
  final Duration maxAge;
  final Future<Directory> Function()? rootDirectoryProvider;
  final DateTime Function()? nowProvider;

  bool _disabled = false;

  DateTime _now() => nowProvider?.call() ?? DateTime.now();

  String _fileNameFor(String url) =>
      '${sha1.convert(utf8.encode(url))}.img';

  Future<Directory?> _resolveCacheDir() async {
    if (_disabled) return null;
    try {
      final baseDir = rootDirectoryProvider != null
          ? await rootDirectoryProvider!()
          : await getTemporaryDirectory();
      final cacheDir = Directory(
        '${baseDir.path}${Platform.pathSeparator}wound_image_cache',
      );
      if (!await cacheDir.exists()) {
        await cacheDir.create(recursive: true);
      }
      return cacheDir;
    } on MissingPluginException {
      _disabled = true;
      return null;
    } catch (error) {
      debugPrint('無法存取本機圖片快取目錄: $error');
      _disabled = true;
      return null;
    }
  }

  @override
  Future<Uint8List?> get(String url) async {
    final cacheDir = await _resolveCacheDir();
    if (cacheDir == null) return null;
    final file = File(
      '${cacheDir.path}${Platform.pathSeparator}${_fileNameFor(url)}',
    );
    if (!await file.exists()) return null;

    try {
      final stat = await file.stat();
      final now = _now();
      if (now.difference(stat.modified) > maxAge) {
        await file.delete();
        return null;
      }
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) {
        await file.delete();
        return null;
      }
      try {
        await file.setLastModified(now);
      } catch (_) {
        // Ignore timestamp touch failures on restricted filesystems.
      }
      return bytes;
    } catch (error) {
      debugPrint('讀取本機圖片快取失敗: $error');
      return null;
    }
  }

  @override
  Future<void> put(String url, Uint8List bytes) async {
    if (bytes.isEmpty || bytes.length > maxBytes) return;
    final cacheDir = await _resolveCacheDir();
    if (cacheDir == null) return;
    final file = File(
      '${cacheDir.path}${Platform.pathSeparator}${_fileNameFor(url)}',
    );
    try {
      await file.writeAsBytes(bytes, flush: true);
      try {
        await file.setLastModified(_now());
      } catch (_) {}
      await _evictIfNeeded(cacheDir);
    } catch (error) {
      debugPrint('寫入本機圖片快取失敗: $error');
    }
  }

  @override
  Future<void> remove(String url) async {
    final cacheDir = await _resolveCacheDir();
    if (cacheDir == null) return;
    final file = File(
      '${cacheDir.path}${Platform.pathSeparator}${_fileNameFor(url)}',
    );
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (error) {
      debugPrint('移除本機圖片快取失敗: $error');
    }
  }

  Future<void> _evictIfNeeded(Directory cacheDir) async {
    final entries = <({File file, DateTime modified, int size})>[];
    final now = _now();
    var totalBytes = 0;

    await for (final entity in cacheDir.list()) {
      if (entity is! File || !entity.path.endsWith('.img')) continue;
      final stat = await entity.stat();
      if (now.difference(stat.modified) > maxAge) {
        try {
          await entity.delete();
        } catch (_) {}
        continue;
      }
      entries.add((file: entity, modified: stat.modified, size: stat.size));
      totalBytes += stat.size;
    }

    if (entries.length <= maxEntries && totalBytes <= maxBytes) return;

    entries.sort((a, b) => a.modified.compareTo(b.modified));
    var remainingCount = entries.length;
    for (final entry in entries) {
      if (remainingCount <= maxEntries && totalBytes <= maxBytes) break;
      try {
        await entry.file.delete();
        remainingCount--;
        totalBytes -= entry.size;
      } catch (_) {}
    }
  }
}

WoundImageDiskCache createPlatformWoundImageDiskCache() =>
    FileWoundImageDiskCache();
