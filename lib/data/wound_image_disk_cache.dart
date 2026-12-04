import 'dart:typed_data';

import 'wound_image_disk_cache_stub.dart'
    if (dart.library.io) 'wound_image_disk_cache_io.dart'
    as impl;

abstract class WoundImageDiskCache {
  Future<Uint8List?> get(String url);

  Future<void> put(String url, Uint8List bytes);

  Future<void> remove(String url);
}

class NoOpWoundImageDiskCache implements WoundImageDiskCache {
  const NoOpWoundImageDiskCache();

  @override
  Future<Uint8List?> get(String url) async => null;

  @override
  Future<void> put(String url, Uint8List bytes) async {}

  @override
  Future<void> remove(String url) async {}
}

WoundImageDiskCache createDefaultWoundImageDiskCache() =>
    impl.createPlatformWoundImageDiskCache();
