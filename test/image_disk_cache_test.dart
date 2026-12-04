import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:wound_care_app2/data/wound_image_disk_cache.dart';
import 'package:wound_care_app2/data/wound_image_disk_cache_io.dart';
import 'package:wound_care_app2/main.dart';

class _InMemoryDiskCache implements WoundImageDiskCache {
  final Map<String, Uint8List> store = {};

  @override
  Future<Uint8List?> get(String url) async => store[url];

  @override
  Future<void> put(String url, Uint8List bytes) async {
    store[url] = bytes;
  }

  @override
  Future<void> remove(String url) async {
    store.remove(url);
  }
}

final _samplePng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/lS8AAAAASUVORK5CYII=',
);

void main() {
  test('FileWoundImageDiskCache stores, reads, removes, expires, and evicts LRU entries', () async {
    final tempDir = await Directory.systemTemp.createTemp('wound_img_cache_');
    addTearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    var currentTime = DateTime(2026, 12, 5, 0, 0);
    final cache = FileWoundImageDiskCache(
      maxEntries: 2,
      maxBytes: 1024,
      maxAge: const Duration(days: 7),
      rootDirectoryProvider: () async => tempDir,
      nowProvider: () => currentTime,
    );

    final bytesA = Uint8List.fromList([1, 2, 3, 4]);
    final bytesB = Uint8List.fromList([5, 6, 7, 8]);
    final bytesC = Uint8List.fromList([9, 10, 11, 12]);

    await cache.put('https://example.test/a.jpg', bytesA);
    currentTime = currentTime.add(const Duration(seconds: 5));
    await cache.put('https://example.test/b.jpg', bytesB);

    // Touch A so B becomes least recently used
    currentTime = currentTime.add(const Duration(seconds: 5));
    expect(await cache.get('https://example.test/a.jpg'), bytesA);

    // Insert C -> exceeds maxEntries=2, should evict B
    currentTime = currentTime.add(const Duration(seconds: 5));
    await cache.put('https://example.test/c.jpg', bytesC);

    expect(await cache.get('https://example.test/b.jpg'), isNull);
    expect(await cache.get('https://example.test/a.jpg'), bytesA);
    expect(await cache.get('https://example.test/c.jpg'), bytesC);

    // Explicit remove deletes cached file
    await cache.remove('https://example.test/c.jpg');
    expect(await cache.get('https://example.test/c.jpg'), isNull);

    // Advance past 7-day TTL -> A should expire and return null
    currentTime = currentTime.add(const Duration(days: 8));
    expect(await cache.get('https://example.test/a.jpg'), isNull);
  });

  testWidgets(
    'DualModalOverlayCard populates disk cache and skips network loader on subsequent loads',
    (WidgetTester tester) async {
      final diskCache = _InMemoryDiskCache();
      var fetchCount = 0;
      final bundle = <String, dynamic>{
        'resourceType': 'Bundle',
        'bodySite': {'text': '足跟'},
        'entry': [
          {
            'resource': {
              'resourceType': 'Media',
              'content': {
                'title': 'RGB Optical Image',
                'url': 'https://storage.example.test/disk-rgb.jpg',
              },
            },
          },
          {
            'resource': {
              'resourceType': 'Media',
              'content': {
                'title': 'Thermal Infrared Image',
                'url': 'https://storage.example.test/disk-thermal.jpg',
              },
            },
          },
        ],
      };

      Future<Uint8List?> loader(String url) async {
        fetchCount++;
        return _samplePng;
      }

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: DualModalOverlayCard(
                docId: 'disk-cached-record',
                data: bundle,
                onDelete: () {},
                imageLoader: loader,
                diskCache: diskCache,
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pumpAndSettle();

      expect(fetchCount, 2);
      expect(find.byType(Image), findsNWidgets(2));

      // Remount card -> should read from diskCache without invoking loader again
      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: DualModalOverlayCard(
                docId: 'disk-cached-record',
                data: bundle,
                onDelete: () {},
                imageLoader: loader,
                diskCache: diskCache,
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pumpAndSettle();

      expect(fetchCount, 2);
      expect(find.byType(Image), findsNWidgets(2));
    },
  );
}
