import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'wound_draft.dart';
import 'wound_draft_store.dart';

/// Persists unsynced wound drafts into the app's private application support
/// directory so images never leak into public galleries and survive crashes or
/// background kills on mobile devices.
class FileWoundDraftStore implements WoundDraftStore {
  FileWoundDraftStore({this.rootDirectoryProvider});

  final Future<Directory> Function()? rootDirectoryProvider;
  final InMemoryWoundDraftStore _fallback = InMemoryWoundDraftStore();
  bool _useFallback = false;

  @override
  bool get persistsToDisk => !_useFallback;

  Future<Directory?> _resolveRootDir() async {
    if (_useFallback) return null;
    try {
      final baseDir = rootDirectoryProvider != null
          ? await rootDirectoryProvider!()
          : await getApplicationSupportDirectory();
      final draftsDir = Directory(
        '${baseDir.path}${Platform.pathSeparator}wound_drafts',
      );
      if (!await draftsDir.exists()) {
        await draftsDir.create(recursive: true);
      }
      return draftsDir;
    } on MissingPluginException {
      _useFallback = true;
      return null;
    } catch (error) {
      debugPrint('無法存取本機草稿目錄，暫改用記憶體模式: $error');
      _useFallback = true;
      return null;
    }
  }

  Directory _draftDir(Directory rootDir, String patientDocId, String bodySite) {
    final sep = Platform.pathSeparator;
    final patientKey = WoundDraft.directoryKey(patientDocId);
    final siteKey = WoundDraft.directoryKey(bodySite);
    return Directory('${rootDir.path}$sep$patientKey$sep$siteKey');
  }

  @override
  Future<void> saveDraft(WoundDraft draft) async {
    final rootDir = await _resolveRootDir();
    if (rootDir == null) {
      await _fallback.saveDraft(draft);
      return;
    }
    final dir = _draftDir(rootDir, draft.patientDocId, draft.bodySite);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final sep = Platform.pathSeparator;
    await Future.wait([
      File('${dir.path}${sep}rgb.jpg').writeAsBytes(draft.rgbBytes, flush: true),
      File(
        '${dir.path}${sep}thermal.jpg',
      ).writeAsBytes(draft.thermalBytes, flush: true),
      File(
        '${dir.path}${sep}meta.json',
      ).writeAsString(jsonEncode(draft.toMetaJson()), flush: true),
    ]);
  }

  Future<WoundDraft?> _readDraftDir(Directory dir) async {
    final sep = Platform.pathSeparator;
    final metaFile = File('${dir.path}${sep}meta.json');
    final rgbFile = File('${dir.path}${sep}rgb.jpg');
    final thermalFile = File('${dir.path}${sep}thermal.jpg');
    if (!await metaFile.exists() ||
        !await rgbFile.exists() ||
        !await thermalFile.exists()) {
      return null;
    }
    try {
      final metaRaw = await metaFile.readAsString();
      final decoded = jsonDecode(metaRaw);
      if (decoded is! Map<String, dynamic>) return null;
      final rgbBytes = await rgbFile.readAsBytes();
      final thermalBytes = await thermalFile.readAsBytes();
      if (rgbBytes.isEmpty || thermalBytes.isEmpty) return null;
      final draft = WoundDraft.fromMetaJson(
        decoded,
        rgbBytes: rgbBytes,
        thermalBytes: thermalBytes,
      );
      if (draft.patientDocId.isEmpty || draft.bodySite.isEmpty) return null;
      return draft;
    } catch (error) {
      debugPrint('讀取本機傷口草稿失敗 (${dir.path}): $error');
      return null;
    }
  }

  @override
  Future<List<WoundDraft>> loadDraftsForPatient(String patientDocId) async {
    final rootDir = await _resolveRootDir();
    if (rootDir == null) {
      return _fallback.loadDraftsForPatient(patientDocId);
    }
    final sep = Platform.pathSeparator;
    final patientDir = Directory(
      '${rootDir.path}$sep${WoundDraft.directoryKey(patientDocId)}',
    );
    if (!await patientDir.exists()) return const [];
    final drafts = <WoundDraft>[];
    await for (final entity in patientDir.list()) {
      if (entity is! Directory) continue;
      final draft = await _readDraftDir(entity);
      if (draft != null && draft.patientDocId == patientDocId) {
        drafts.add(draft);
      }
    }
    return drafts;
  }

  @override
  Future<List<WoundDraft>> loadAllDrafts() async {
    final rootDir = await _resolveRootDir();
    if (rootDir == null) {
      return _fallback.loadAllDrafts();
    }
    if (!await rootDir.exists()) return const [];
    final drafts = <WoundDraft>[];
    await for (final patientEntity in rootDir.list()) {
      if (patientEntity is! Directory) continue;
      await for (final siteEntity in patientEntity.list()) {
        if (siteEntity is! Directory) continue;
        final draft = await _readDraftDir(siteEntity);
        if (draft != null) drafts.add(draft);
      }
    }
    return drafts;
  }

  @override
  Future<void> deleteDraft({
    required String patientDocId,
    required String bodySite,
  }) async {
    final rootDir = await _resolveRootDir();
    if (rootDir == null) {
      await _fallback.deleteDraft(
        patientDocId: patientDocId,
        bodySite: bodySite,
      );
      return;
    }
    final dir = _draftDir(rootDir, patientDocId, bodySite);
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
    final patientDir = dir.parent;
    if (await patientDir.exists()) {
      final remaining = await patientDir.list().isEmpty;
      if (remaining) {
        await patientDir.delete();
      }
    }
  }
}

WoundDraftStore createPlatformWoundDraftStore() => FileWoundDraftStore();
