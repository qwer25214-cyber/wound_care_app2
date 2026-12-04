import 'wound_draft.dart';
import 'wound_draft_store_stub.dart'
    if (dart.library.io) 'wound_draft_store_io.dart'
    as impl;

abstract class WoundDraftStore {
  /// Whether drafts persist across app restarts on the current platform.
  bool get persistsToDisk;

  Future<void> saveDraft(WoundDraft draft);

  Future<List<WoundDraft>> loadDraftsForPatient(String patientDocId);

  Future<List<WoundDraft>> loadAllDrafts();

  Future<void> deleteDraft({
    required String patientDocId,
    required String bodySite,
  });
}

class InMemoryWoundDraftStore implements WoundDraftStore {
  final Map<String, Map<String, WoundDraft>> _drafts = {};

  @override
  bool get persistsToDisk => false;

  @override
  Future<void> saveDraft(WoundDraft draft) async {
    _drafts.putIfAbsent(draft.patientDocId, () => {})[draft.bodySite] = draft;
  }

  @override
  Future<List<WoundDraft>> loadDraftsForPatient(String patientDocId) async {
    final map = _drafts[patientDocId];
    if (map == null) return const [];
    return map.values.toList();
  }

  @override
  Future<List<WoundDraft>> loadAllDrafts() async {
    return [
      for (final bySite in _drafts.values) ...bySite.values,
    ];
  }

  @override
  Future<void> deleteDraft({
    required String patientDocId,
    required String bodySite,
  }) async {
    final map = _drafts[patientDocId];
    if (map == null) return;
    map.remove(bodySite);
    if (map.isEmpty) {
      _drafts.remove(patientDocId);
    }
  }
}

WoundDraftStore createDefaultWoundDraftStore() =>
    impl.createPlatformWoundDraftStore();
