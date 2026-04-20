import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';
import 'package:video_thumbnail/video_thumbnail.dart' as vt;
import '../models/mind_map_node.dart';

// ─── ページモデル ─────────────────────────────────────────────────────────────

class MindMapPage {
  final String id;
  String name;
  final Map<String, MindMapNode> nodes;
  final List<NodeConnection> connections;

  MindMapPage({
    required this.id,
    required this.name,
    Map<String, MindMapNode>? nodes,
    List<NodeConnection>? connections,
  })  : nodes = nodes ?? {},
        connections = connections ?? [];

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'nodes': nodes.values.map((n) => n.toJson()).toList(),
        'connections': connections.map((c) => c.toJson()).toList(),
      };

  factory MindMapPage.fromJson(Map<String, dynamic> json) {
    final page = MindMapPage(
      id: json['id'] as String,
      name: json['name'] as String,
    );
    final nodeList = json['nodes'] as List<dynamic>? ?? [];
    for (final item in nodeList) {
      final node = MindMapNode.fromJson(item as Map<String, dynamic>);
      page.nodes[node.id] = node;
    }
    final connList = json['connections'] as List<dynamic>? ?? [];
    for (final item in connList) {
      page.connections
          .add(NodeConnection.fromJson(item as Map<String, dynamic>));
    }
    // v2 legacy: parentId/childIds → connections 移行
    if (connList.isEmpty) {
      _migrateLegacyConnections(json, page);
    }
    return page;
  }

  static void _migrateLegacyConnections(
      Map<String, dynamic> json, MindMapPage page) {
    final nodeList = json['nodes'] as List<dynamic>? ?? [];
    for (final item in nodeList) {
      final m = item as Map<String, dynamic>;
      final parentId = m['parentId'] as String?;
      final nodeId = m['id'] as String;
      if (parentId != null && page.nodes.containsKey(parentId)) {
        page.connections.add(NodeConnection(
          fromId: parentId,
          fromAnchor: AnchorDirection.east,
          toId: nodeId,
          toAnchor: AnchorDirection.west,
        ));
      }
    }
  }
}

// ─── Undo/Redo スナップショット ───────────────────────────────────────────────

/// チャンネル動画キューデータ
class ChannelVideoQueue {
  final List<String> videoIds;
  final List<String> titles;
  ChannelVideoQueue({required this.videoIds, required this.titles});
}

class _PageSnapshot {
  final Map<String, MindMapNode> nodes;
  final List<NodeConnection> connections;
  final Map<String, Set<String>> namedGroups;

  _PageSnapshot({
    required this.nodes,
    required this.connections,
    required this.namedGroups,
  });

  factory _PageSnapshot.from(MindMapPage page,
      Map<String, Set<String>> groups) =>
      _PageSnapshot(
        nodes: Map.fromEntries(
            page.nodes.entries.map((e) => MapEntry(e.key, e.value))),
        connections: List.of(page.connections),
        namedGroups: Map.fromEntries(
            groups.entries.map((e) => MapEntry(e.key, Set.of(e.value)))),
      );
}

// ─── プロバイダー ─────────────────────────────────────────────────────────────

class MindMapProvider extends ChangeNotifier {
  final List<MindMapPage> _pages = [];
  int _currentPageIndex = 0;
  String? _selectedNodeId;
  static const _storageKey = 'mindmap_pages_v3';
  final _uuid = const Uuid();

  // ── Firebase REST API 設定（環境変数で上書き可能） ────────────────────────
  // ビルド時に --dart-define=FIREBASE_PROJECT_ID=xxx などで指定
  static const String _firestoreProjectId = String.fromEnvironment(
      'FIREBASE_PROJECT_ID',
      defaultValue: ''); // ← Firebaseプロジェクト名(例: mindmap-b6115)
  static const String _authApiKey = String.fromEnvironment(
      'FIREBASE_API_KEY_REST',
      defaultValue: ''); // ← REST用ウェブAPIキー(AIzaSy...)

  // 自動生成URL
  static String get _firestoreBaseUrl =>
      'https://firestore.googleapis.com/v1/projects/$_firestoreProjectId/databases/(default)/documents';
  static const String _authUrl =
      'https://identitytoolkit.googleapis.com/v1/accounts:signUp';

  String? _idToken;          // Firebase認証トークン
  String? _uid;              // Firebase匿名UID（端末固有）
  String? _displayName;      // ユーザー表示名（メッセージング用）
  String? _syncGroupId;      // 現在「アクティブ」な同期グループID（後方互換のため残す）
  /// 参加中の同期グループ一覧（複数所属対応）
  final List<String> _joinedGroupIds = [];
  /// ページID → 自動同期するグループID（指定なければアクティブグループを使用）
  final Map<String, String> _pageGroupBindings = {};
  Timer? _syncTimer;
  bool _firestoreSyncing = false;
  bool _firebaseEnabled = false;

  /// fetchCloudPageList 時に一時キャッシュする namedGroups JSON (pageId → JSON文字列)
  final Map<String, String> _cloudPageGroupsCache = {};

  // Firebase Storage
  static const String _storageBucket = 'mindmap-b6115.firebasestorage.app';
  static String get _storageUploadUrl =>
      'https://firebasestorage.googleapis.com/v0/b/$_storageBucket/o';

  // 同期状態の外部公開
  bool get isSyncEnabled => _firebaseEnabled && _syncGroupId != null;
  String? get currentGroupId => _syncGroupId;

  /// 参加中の全グループID
  List<String> get joinedGroupIds => List.unmodifiable(_joinedGroupIds);

  /// ページに紐づくグループID（未設定なら現在のアクティブグループ）
  String? getPageGroupId(String pageId) =>
      _pageGroupBindings[pageId] ?? _syncGroupId;

  /// ページに自動同期グループを紐付け
  Future<void> setPageGroupId(String pageId, String? groupId) async {
    if (groupId == null || groupId.isEmpty) {
      _pageGroupBindings.remove(pageId);
    } else {
      _pageGroupBindings[pageId] = groupId;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('pageGroupBindings', jsonEncode(_pageGroupBindings));
    notifyListeners();
  }

  Future<void> _loadJoinedGroups() async {
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList('joinedGroupIds');
    if (list != null) {
      _joinedGroupIds
        ..clear()
        ..addAll(list);
    }
    // 旧 syncGroupId があれば一覧に含める（後方互換）
    final legacy = prefs.getString('syncGroupId');
    if (legacy != null && legacy.isNotEmpty &&
        !_joinedGroupIds.contains(legacy)) {
      _joinedGroupIds.add(legacy);
    }
    final bindStr = prefs.getString('pageGroupBindings');
    if (bindStr != null) {
      try {
        final m = jsonDecode(bindStr) as Map<String, dynamic>;
        _pageGroupBindings
          ..clear()
          ..addAll(m.map((k, v) => MapEntry(k, v as String)));
      } catch (_) {}
    }
  }

  Future<void> _saveJoinedGroups() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('joinedGroupIds', _joinedGroupIds);
  }

  // ─── ユーザー名 ────────────────────────────────────────────────────────────

  String get displayName => _displayName ?? '';
  String? get currentUid => _uid;

  Future<void> loadDisplayName() async {
    final prefs = await SharedPreferences.getInstance();
    _displayName = prefs.getString('displayName');
    notifyListeners();
  }

  /// ユーザー名を保存し、Firestore /users/{uid} にも反映
  Future<void> setDisplayName(String name) async {
    _displayName = name.trim();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('displayName', _displayName!);
    notifyListeners();
    if (_firebaseEnabled && _idToken != null && _uid != null) {
      try {
        await _ensureFreshToken();
        final url = '$_firestoreBaseUrl/users/$_uid';
        await http.patch(
          Uri.parse('$url?updateMask.fieldPaths=displayName&updateMask.fieldPaths=lastSeen'),
          headers: {
            'Authorization': 'Bearer $_idToken',
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'fields': {
              'displayName': {'stringValue': _displayName!},
              'lastSeen': {'stringValue': DateTime.now().toIso8601String()},
            },
          }),
        );
        // 各グループメンバー情報も更新
        for (final gid in _joinedGroupIds) {
          await _registerMember(gid);
        }
      } catch (e) {
        debugPrint('displayName 同期エラー: $e');
      }
    }
  }

  // ─── メッセージング ────────────────────────────────────────────────────────

  /// 個別/グループにメッセージを送信
  /// [toUid] 宛先UID（個別送信時）
  /// [toGroupId] 宛先グループID（グループ送信時）
  /// どちらか一方を指定
  Future<bool> sendMessage({
    String? toUid,
    String? toGroupId,
    required String text,
  }) async {
    if (text.trim().isEmpty) return false;
    if (toUid == null && toGroupId == null) return false;
    if (!_firebaseEnabled || _idToken == null || _uid == null) {
      throw Exception('Firebase未接続');
    }
    try {
      await _ensureFreshToken();
      final msgId = _uuid.v4();
      final url = '$_firestoreBaseUrl/messages?documentId=$msgId';
      final fields = <String, Map<String, String>>{
        'fromUid': {'stringValue': _uid!},
        'fromName': {'stringValue': _displayName ?? '匿名'},
        'text': {'stringValue': text.trim()},
        'timestamp': {'stringValue': DateTime.now().toUtc().toIso8601String()},
        'read': {'booleanValue': 'false'} as dynamic,
      };
      if (toUid != null) fields['toUid'] = {'stringValue': toUid};
      if (toGroupId != null) fields['toGroupId'] = {'stringValue': toGroupId};
      final body = jsonEncode({'fields': _normalizeFields(fields)});
      final res = await http.post(
        Uri.parse(url),
        headers: {
          'Authorization': 'Bearer $_idToken',
          'Content-Type': 'application/json',
        },
        body: body,
      );
      return res.statusCode == 200;
    } catch (e) {
      debugPrint('sendMessage error: $e');
      rethrow;
    }
  }

  /// Firestore JSONで bool は {'booleanValue': true} として送る必要があるための補助
  Map<String, dynamic> _normalizeFields(Map<String, Map<String, dynamic>> raw) {
    final out = <String, dynamic>{};
    raw.forEach((k, v) {
      // 'booleanValue' を文字列で渡してきた場合は bool に変換
      if (v.containsKey('booleanValue') && v['booleanValue'] is String) {
        out[k] = {'booleanValue': v['booleanValue'] == 'true'};
      } else {
        out[k] = v;
      }
    });
    return out;
  }

  /// 自分宛 + 自分が所属するグループ宛のメッセージを取得（新しい順）
  Future<List<Map<String, dynamic>>> fetchMyMessages({int limit = 50}) async {
    if (!_firebaseEnabled || _idToken == null || _uid == null) return [];
    try {
      await _ensureFreshToken();
      // Firestore REST の structuredQuery で OR 条件は使えないため、
      // 全件 GET → クライアント側でフィルタ（メッセージ数が多くなったら要改善）
      final url = '$_firestoreBaseUrl/messages?pageSize=200';
      final res = await http.get(
        Uri.parse(url),
        headers: {'Authorization': 'Bearer $_idToken'},
      );
      if (res.statusCode != 200) return [];
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final docs = data['documents'] as List<dynamic>? ?? [];
      final result = <Map<String, dynamic>>[];
      for (final doc in docs) {
        try {
          final docName = doc['name'] as String;
          final msgId = docName.split('/').last;
          final fields = doc['fields'] as Map<String, dynamic>? ?? {};
          final toUid = _firestoreStr(fields['toUid']);
          final toGroupId = _firestoreStr(fields['toGroupId']);
          final fromUid = _firestoreStr(fields['fromUid']) ?? '';
          // 宛先判定: 自分宛 or 自分のグループ宛 or 自分が送信
          final isToMe = toUid == _uid;
          final isToMyGroup =
              toGroupId != null && _joinedGroupIds.contains(toGroupId);
          final isFromMe = fromUid == _uid;
          if (!isToMe && !isToMyGroup && !isFromMe) continue;
          result.add({
            'id': msgId,
            'fromUid': fromUid,
            'fromName': _firestoreStr(fields['fromName']) ?? '匿名',
            'toUid': toUid ?? '',
            'toGroupId': toGroupId ?? '',
            'text': _firestoreStr(fields['text']) ?? '',
            'timestamp': _firestoreStr(fields['timestamp']) ?? '',
            'read': (fields['read']?['booleanValue'] as bool?) ?? false,
            'isFromMe': isFromMe,
          });
        } catch (_) {}
      }
      result.sort((a, b) =>
          (b['timestamp'] as String).compareTo(a['timestamp'] as String));
      if (result.length > limit) result.removeRange(limit, result.length);
      return result;
    } catch (e) {
      debugPrint('fetchMyMessages error: $e');
      return [];
    }
  }

  /// メッセージを既読に
  Future<void> markMessageRead(String msgId) async {
    if (!_firebaseEnabled || _idToken == null) return;
    try {
      await _ensureFreshToken();
      final url = '$_firestoreBaseUrl/messages/$msgId'
          '?updateMask.fieldPaths=read';
      await http.patch(
        Uri.parse(url),
        headers: {
          'Authorization': 'Bearer $_idToken',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'fields': {'read': {'booleanValue': true}},
        }),
      );
    } catch (e) {
      debugPrint('markMessageRead error: $e');
    }
  }

  /// メッセージを削除
  Future<bool> deleteMessage(String msgId) async {
    if (!_firebaseEnabled || _idToken == null) return false;
    try {
      await _ensureFreshToken();
      final url = '$_firestoreBaseUrl/messages/$msgId';
      final res = await http.delete(
        Uri.parse(url),
        headers: {'Authorization': 'Bearer $_idToken'},
      );
      return res.statusCode == 200 || res.statusCode == 204;
    } catch (e) {
      debugPrint('deleteMessage error: $e');
      return false;
    }
  }

  /// 指定グループのメンバー一覧（displayName付き）を取得
  Future<List<Map<String, String>>> fetchGroupMembers(String groupId) async {
    if (!_firebaseEnabled || _idToken == null) return [];
    try {
      await _ensureFreshToken();
      final url = '$_firestoreBaseUrl/groups/$groupId/members';
      final res = await http.get(
        Uri.parse(url),
        headers: {'Authorization': 'Bearer $_idToken'},
      );
      if (res.statusCode != 200) return [];
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final docs = data['documents'] as List<dynamic>? ?? [];
      final result = <Map<String, String>>[];
      for (final doc in docs) {
        try {
          final fields = doc['fields'] as Map<String, dynamic>? ?? {};
          final uid = _firestoreStr(fields['uid']) ?? '';
          if (uid.isEmpty) continue;
          final name = _firestoreStr(fields['displayName']) ?? '匿名';
          result.add({'uid': uid, 'displayName': name});
        } catch (_) {}
      }
      return result;
    } catch (e) {
      debugPrint('fetchGroupMembers error: $e');
      return [];
    }
  }

  // ── 自動同期（マップ単位）──────────────────────────────────────────
  final Set<String> _autoSyncPageIds = {};
  Timer? _autoSyncDebounce;

  bool isPageAutoSync(String pageId) => _autoSyncPageIds.contains(pageId);

  Future<void> setPageAutoSync(String pageId, bool enabled) async {
    if (enabled) {
      _autoSyncPageIds.add(pageId);
    } else {
      _autoSyncPageIds.remove(pageId);
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('autoSyncPageIds', _autoSyncPageIds.toList());
    notifyListeners();
  }

  Future<void> _loadAutoSyncPageIds() async {
    final prefs = await SharedPreferences.getInstance();
    final ids = prefs.getStringList('autoSyncPageIds');
    if (ids != null) _autoSyncPageIds.addAll(ids);
  }

  /// 自動同期をトリガー（デバウンス付き）
  void _triggerAutoSync() {
    if (!_firebaseEnabled || _syncGroupId == null) return;
    if (_isUploading || _firestoreSyncing) return;
    _autoSyncDebounce?.cancel();
    _autoSyncDebounce = Timer(const Duration(seconds: 3), () {
      _performAutoSync();
    });
  }

  Future<void> _performAutoSync() async {
    if (!_firebaseEnabled || _syncGroupId == null) return;
    if (_isUploading || _firestoreSyncing) return;
    if (_autoSyncPageIds.isEmpty) return;

    // 現在存在するページでautoSync有効なもののみ
    final targets = _pages
        .where((p) => _autoSyncPageIds.contains(p.id))
        .map((p) => p.id)
        .toList();
    if (targets.isEmpty) return;

    try {
      await _ensureFreshToken();
      _firestoreSyncing = true;
      for (final pageId in targets) {
        await _savePageToFirestore(pageId);
      }
    } catch (e) {
      debugPrint('自動同期エラー: $e');
    } finally {
      _firestoreSyncing = false;
    }
  }

  // ── アップロード進捗管理 ──
  /// nodeId → アップロード進捗 (0.0〜1.0)
  final Map<String, double> _uploadProgress = {};
  /// nodeId → アップロード中かどうか
  final Map<String, bool> _uploading = {};
  /// 最新のアップロードエラーメッセージ（SnackBar等で表示用）
  String? lastUploadError;

  /// 指定ノードのアップロード進捗を取得（null=アップロードなし）
  double? getUploadProgress(String nodeId) =>
      _uploading[nodeId] == true ? _uploadProgress[nodeId] : null;

  // ── Undo/Redo ──
  static const int _maxHistory = 50;
  final Map<String, List<_PageSnapshot>> _undoStacks = {};
  final Map<String, List<_PageSnapshot>> _redoStacks = {};
  /// ページIDごとの最終編集日時（_pushUndo時に更新）
  final Map<String, DateTime> _pageLastEditedAt = {};

  String get _pageId => _pages.isNotEmpty ? _pages[_currentPageIndex].id : '';

  bool get canUndo => (_undoStacks[_pageId]?.length ?? 0) > 0;
  bool get canRedo => (_redoStacks[_pageId]?.length ?? 0) > 0;

  /// 現在のページ状態をUndo履歴に積む（変更前に呼ぶ）
  void _pushUndo() {
    final id = _pageId;
    if (id.isEmpty) return;
    _undoStacks.putIfAbsent(id, () => []);
    _redoStacks.putIfAbsent(id, () => []);
    final groups = _namedGroups[id] ?? {};
    _undoStacks[id]!.add(_PageSnapshot.from(currentPage, groups));
    if (_undoStacks[id]!.length > _maxHistory) {
      _undoStacks[id]!.removeAt(0);
    }
    _redoStacks[id]!.clear(); // 新操作でRedoを消す
    _pageLastEditedAt[id] = DateTime.now(); // 編集日時を更新
  }

  void undo() {
    final id = _pageId;
    final stack = _undoStacks[id];
    if (stack == null || stack.isEmpty) return;
    final snap = stack.removeLast();
    _redoStacks.putIfAbsent(id, () => []);
    final groups = _namedGroups[id] ?? {};
    _redoStacks[id]!.add(_PageSnapshot.from(currentPage, groups));
    _applySnapshot(snap, id);
    _saveToStorage();
    _saveNamedGroups(); // 付箋状態も永続化
    notifyListeners();
  }

  void redo() {
    final id = _pageId;
    final stack = _redoStacks[id];
    if (stack == null || stack.isEmpty) return;
    final snap = stack.removeLast();
    _undoStacks.putIfAbsent(id, () => []);
    final groups = _namedGroups[id] ?? {};
    _undoStacks[id]!.add(_PageSnapshot.from(currentPage, groups));
    _applySnapshot(snap, id);
    _saveToStorage();
    _saveNamedGroups(); // 付箋状態も永続化
    notifyListeners();
  }

  void _applySnapshot(_PageSnapshot snap, String pageId) {
    currentPage.nodes
      ..clear()
      ..addAll(snap.nodes);
    currentPage.connections
      ..clear()
      ..addAll(snap.connections);
    _namedGroups[pageId] = Map.fromEntries(
        snap.namedGroups.entries.map((e) => MapEntry(e.key, Set.of(e.value))));
  }

  double defaultTitleFontSize = 15.0;
  double defaultMemoFontSize = 12.0;
  final Set<String> _generatedVideoIds = {};

  // ── スナップ（配置候補）の有効/無効 ─────────────────────────────────────
  bool _snapEnabled = true;
  bool get snapEnabled => _snapEnabled;
  Future<void> setSnapEnabled(bool v) async {
    _snapEnabled = v;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('snapEnabled', v);
    notifyListeners();
  }

  // ── チャンネル展開モード ─────────────────────────────────────────────
  // 'videos' = 本編のみ, 'shorts' = ショートのみ, 'both' = 両方
  String _channelMode = 'videos';
  String get channelMode => _channelMode;
  Future<void> setChannelMode(String mode) async {
    if (mode != 'videos' && mode != 'shorts' && mode != 'both') return;
    _channelMode = mode;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('channelMode', mode);
    notifyListeners();
  }

  // ── 互換用: 旧 includeShorts API ─────────────────────────────────────
  bool get includeShorts => _channelMode != 'videos';
  Future<void> setIncludeShorts(bool v) async {
    await setChannelMode(v ? 'both' : 'videos');
  }

  // ── 自動削除モード（見終わったら消して常にN件表示）──────────────────
  bool _autoDeleteWatched = false;
  bool get autoDeleteWatched => _autoDeleteWatched;
  int _unwatchedLimit = 5;
  int get unwatchedLimit => _unwatchedLimit;

  Future<void> setAutoDeleteWatched(bool v) async {
    _autoDeleteWatched = v;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('autoDeleteWatched', v);
    notifyListeners();
  }

  Future<void> setUnwatchedLimit(int v) async {
    _unwatchedLimit = v.clamp(1, 50);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('unwatchedLimit', _unwatchedLimit);
    notifyListeners();
  }

  // ── チャンネル動画キュー（自動補充用）─────────────────────────────
  // parentNodeId → { 全videoIds, 全titles, 現在表示済みindex }
  final Map<String, ChannelVideoQueue> _channelQueues = {};

  void registerChannelQueue(String parentId, List<String> videoIds,
      List<String> titles) {
    _channelQueues[parentId] = ChannelVideoQueue(
        videoIds: List.of(videoIds), titles: List.of(titles));
    _saveChannelQueues();
  }

  ChannelVideoQueue? getChannelQueue(String parentId) =>
      _channelQueues[parentId];

  Future<void> _saveChannelQueues() async {
    final prefs = await SharedPreferences.getInstance();
    final map = <String, dynamic>{};
    for (final e in _channelQueues.entries) {
      map[e.key] = {
        'videoIds': e.value.videoIds,
        'titles': e.value.titles,
      };
    }
    await prefs.setString('channelQueues', jsonEncode(map));
  }

  Future<void> _loadChannelQueues() async {
    final prefs = await SharedPreferences.getInstance();
    final str = prefs.getString('channelQueues');
    if (str == null) return;
    try {
      final map = jsonDecode(str) as Map<String, dynamic>;
      for (final e in map.entries) {
        final data = e.value as Map<String, dynamic>;
        _channelQueues[e.key] = ChannelVideoQueue(
          videoIds: List<String>.from(data['videoIds'] as List),
          titles: List<String>.from(data['titles'] as List),
        );
      }
    } catch (_) {}
  }

  // ── 視聴完了トラッキング ──────────────────────────────────────────
  final Set<String> _fullyWatchedVideoIds = {};

  /// 動画が最後まで再生された時に呼ぶ（FlutterEndedから）
  void markVideoFullyWatched(String videoId) {
    _fullyWatchedVideoIds.add(videoId);
  }

  /// プレーヤーを閉じた後に呼ぶ: 視聴完了した動画ノードを削除 → 詰めて → 補充
  void processWatchedAndRefill(String? parentId) {
    if (!_autoDeleteWatched) return;
    if (parentId == null) return;
    if (_fullyWatchedVideoIds.isEmpty) return;

    final queue = _channelQueues[parentId];

    // 親の子ノードで視聴完了したものを特定
    final toDelete = <String>[];
    for (final c in currentPage.connections.toList()) {
      if (c.fromId == parentId) {
        final child = currentPage.nodes[c.toId];
        if (child == null) continue;
        final vid = _extractYtVideoId(child.youtubeUrl ?? '');
        if (vid != null && _fullyWatchedVideoIds.contains(vid)) {
          toDelete.add(c.toId);
        }
      }
    }

    if (toDelete.isEmpty) {
      _fullyWatchedVideoIds.clear();
      return;
    }

    _pushUndo();

    // 削除（generatedVideoIdsには残す→再追加を防止）
    for (final id in toDelete) {
      currentPage.nodes.remove(id);
      currentPage.connections.removeWhere(
          (c) => c.fromId == id || c.toId == id);
    }

    // 残った子ノードをY座標順にソートして詰め直す
    final parentNode = currentPage.nodes[parentId];
    if (parentNode == null) {
      _fullyWatchedVideoIds.clear();
      _saveToStorage();
      notifyListeners();
      return;
    }

    final remainingChildren = <MindMapNode>[];
    for (final c in currentPage.connections) {
      if (c.fromId == parentId) {
        final child = currentPage.nodes[c.toId];
        if (child != null) remainingChildren.add(child);
      }
    }
    remainingChildren.sort((a, b) => a.position.dy.compareTo(b.position.dy));

    // 先頭の子ノードのY座標を基準に詰め直す
    const gap = 16.0;
    double currentY;
    if (remainingChildren.isNotEmpty) {
      // 元の先頭位置を基準に
      final firstOrigY = remainingChildren.first.position.dy;
      currentY = firstOrigY;
    } else {
      currentY = parentNode.position.dy;
    }

    for (final child in remainingChildren) {
      if ((child.position.dy - currentY).abs() > 0.5) {
        currentPage.nodes[child.id] = child.copyWith(
          position: Offset(child.position.dx, currentY),
        );
      }
      final updatedChild = currentPage.nodes[child.id]!;
      currentY = updatedChild.position.dy + updatedChild.visualHeight + gap;
    }

    // 不足分を下に補充
    if (queue != null) {
      final unwatchedCount = remainingChildren.length;
      final needed = _unwatchedLimit - unwatchedCount;
      if (needed > 0) {
        _refillFromQueueAt(parentId, needed, currentY);
      }
    }

    _fullyWatchedVideoIds.clear();
    _saveToStorage();
    _saveGeneratedIds();
    notifyListeners();
  }

  /// 動画を視聴済みにしてノードを自動削除 & 次の未視聴動画を補充
  void markVideoWatchedAndRefill(String nodeId) {
    if (!_autoDeleteWatched) return;
    final node = currentPage.nodes[nodeId];
    if (node == null) return;
    // YouTube動画ノードでなければ無視
    final ytUrl = node.youtubeUrl ?? '';
    if (ytUrl.isEmpty) return;
    final videoId = _extractYtVideoId(ytUrl);
    if (videoId == null) return;

    // この動画が属する親ノード（チャンネル）を探す
    String? parentId;
    for (final c in currentPage.connections) {
      if (c.toId == nodeId) {
        parentId = c.fromId;
        break;
      }
    }
    // 視聴完了済みとしてマークしてからprocessで処理
    _fullyWatchedVideoIds.add(videoId);
    processWatchedAndRefill(parentId);
  }

  /// キューから未生成の動画をN件、指定Y座標から追加
  void _refillFromQueueAt(String parentId, int count, double startY) {
    final queue = _channelQueues[parentId];
    if (queue == null) return;
    final parentNode = currentPage.nodes[parentId];
    if (parentNode == null) return;

    const gap = 16.0;
    int added = 0;
    double currentY = startY;

    for (int i = 0; i < queue.videoIds.length && added < count; i++) {
      final vid = queue.videoIds[i];
      if (_generatedVideoIds.contains(vid)) continue;

      final childId = _uuid.v4();
      final title = i < queue.titles.length ? queue.titles[i] : 'Video';
      final child = MindMapNode(
        id: childId,
        title: title,
        position: Offset(parentNode.position.dx + 200, currentY),
        youtubeUrl: 'https://www.youtube.com/watch?v=$vid',
        contentType: NodeContentType.youtube,
        color: _childColor(),
      );
      currentPage.nodes[childId] = child;
      currentPage.connections.add(NodeConnection(
        fromId: parentId,
        fromAnchor: AnchorDirection.east,
        toId: childId,
        toAnchor: AnchorDirection.west,
      ));
      _generatedVideoIds.add(vid);
      currentY += child.visualHeight + gap;
      added++;
    }
  }

  static String? _extractYtVideoId(String url) {
    for (final p in [
      RegExp(r'[?&]v=([a-zA-Z0-9_-]{11})'),
      RegExp(r'youtu\.be/([a-zA-Z0-9_-]{11})'),
      RegExp(r'/shorts/([a-zA-Z0-9_-]{11})'),
    ]) {
      final m = p.firstMatch(url);
      if (m != null) return m.group(1);
    }
    return null;
  }

  // ── フィルター設定 ───────────────────────────────────────────────
  int _minViewCount = 0;
  int get minViewCount => _minViewCount;
  String _includeKeywords = '';
  String get includeKeywords => _includeKeywords;
  String _excludeKeywords = '';
  String get excludeKeywords => _excludeKeywords;

  Future<void> setMinViewCount(int v) async {
    _minViewCount = v.clamp(0, 999999999);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('minViewCount', _minViewCount);
    notifyListeners();
  }

  Future<void> setIncludeKeywords(String v) async {
    _includeKeywords = v;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('chFilterInclude', v);
    notifyListeners();
  }

  Future<void> setExcludeKeywords(String v) async {
    _excludeKeywords = v;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('chFilterExclude', v);
    notifyListeners();
  }

  /// フィルターを適用して動画リストを絞り込む
  /// viewCounts が空なら再生数フィルターはスキップ
  (List<String>, List<String>) filterChannelVideos(
      List<String> videoIds, List<String> titles,
      {List<int>? viewCounts}) {
    final filteredIds = <String>[];
    final filteredTitles = <String>[];
    final incWords = _includeKeywords
        .split(',')
        .map((s) => s.trim().toLowerCase())
        .where((s) => s.isNotEmpty)
        .toList();
    final excWords = _excludeKeywords
        .split(',')
        .map((s) => s.trim().toLowerCase())
        .where((s) => s.isNotEmpty)
        .toList();

    for (int i = 0; i < videoIds.length; i++) {
      final title = i < titles.length ? titles[i] : '';
      final lower = title.toLowerCase();

      // 再生数フィルタ
      if (viewCounts != null &&
          _minViewCount > 0 &&
          i < viewCounts.length &&
          viewCounts[i] >= 0 &&
          viewCounts[i] < _minViewCount) {
        continue;
      }

      // 一致ワードフィルタ（いずれかを含む必要がある）
      if (incWords.isNotEmpty) {
        bool found = false;
        for (final w in incWords) {
          if (lower.contains(w)) {
            found = true;
            break;
          }
        }
        if (!found) continue;
      }

      // 除外ワードフィルタ（いずれかを含んだら除外）
      if (excWords.isNotEmpty) {
        bool excluded = false;
        for (final w in excWords) {
          if (lower.contains(w)) {
            excluded = true;
            break;
          }
        }
        if (excluded) continue;
      }

      filteredIds.add(videoIds[i]);
      filteredTitles.add(title);
    }
    return (filteredIds, filteredTitles);
  }

  // ── AI（Gemini API）設定 ──────────────────────────────────────────────────
  String? _geminiApiKey;
  String? get geminiApiKey => _geminiApiKey;
  bool get hasGeminiKey => (_geminiApiKey ?? '').isNotEmpty;

  Future<void> setGeminiApiKey(String key) async {
    _geminiApiKey = key.trim();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('gemini_api_key', _geminiApiKey!);
    notifyListeners();
  }

  // ── AI生成設定 ──────────────────────────────────────────────────
  /// 生成深さ: 1=子ノードのみ, 2=子＋孫ノード
  int aiDepth = 1;
  /// 子ノード生成数の範囲
  int aiChildMin = 5;
  int aiChildMax = 8;
  /// 孫ノード生成数の範囲（aiDepth==2 の場合のみ使用）
  int aiGrandchildMin = 3;
  int aiGrandchildMax = 5;
  /// 選択モデル: 'flash' または 'pro'
  String aiModelTier = 'flash';

  // ── 使用量トラッキング ──────────────────────────────────────────────────
  /// 直近のリクエストのトークン数とコスト
  int lastInputTokens = 0;
  int lastOutputTokens = 0;
  double lastCostUsd = 0.0;
  /// 累計使用量（永続化）
  int totalInputTokens = 0;
  int totalOutputTokens = 0;
  double totalCostUsd = 0.0;

  /// Gemini API価格（2026年4月時点、USD/1M トークン）
  /// - Flash (gemini-2.5-flash): $0.30 input / $2.50 output
  /// - Pro   (gemini-2.5-pro):   $1.25 input / $10.00 output
  static const Map<String, Map<String, double>> _pricing = {
    'flash': {'input': 0.30, 'output': 2.50},
    'pro':   {'input': 1.25, 'output': 10.00},
  };

  /// コスト計算（USD）
  static double calcCostUsd(String tier, int inputTokens, int outputTokens) {
    final p = _pricing[tier] ?? _pricing['flash']!;
    final ic = (inputTokens / 1000000) * p['input']!;
    final oc = (outputTokens / 1000000) * p['output']!;
    return ic + oc;
  }

  /// USDを日本円に概算変換（1 USD ≒ 170円で固定）
  static double usdToJpy(double usd) => usd * 170.0;

  /// 金額を整形（$0.0012 / ¥0.19 のように）
  static String formatCost(double usd) {
    final jpy = usdToJpy(usd);
    if (usd < 0.01) {
      return '\$${usd.toStringAsFixed(4)} (約¥${jpy.toStringAsFixed(2)})';
    }
    return '\$${usd.toStringAsFixed(3)} (約¥${jpy.toStringAsFixed(2)})';
  }

  Future<void> _loadAiSettings() async {
    final prefs = await SharedPreferences.getInstance();
    aiDepth = prefs.getInt('aiDepth') ?? 1;
    aiChildMin = prefs.getInt('aiChildMin') ?? 5;
    aiChildMax = prefs.getInt('aiChildMax') ?? 8;
    aiGrandchildMin = prefs.getInt('aiGrandchildMin') ?? 3;
    aiGrandchildMax = prefs.getInt('aiGrandchildMax') ?? 5;
    aiModelTier = prefs.getString('aiModelTier') ?? 'flash';
    totalInputTokens = prefs.getInt('totalInputTokens') ?? 0;
    totalOutputTokens = prefs.getInt('totalOutputTokens') ?? 0;
    totalCostUsd = prefs.getDouble('totalCostUsd') ?? 0.0;
  }

  Future<void> saveAiSettings() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('aiDepth', aiDepth);
    await prefs.setInt('aiChildMin', aiChildMin);
    await prefs.setInt('aiChildMax', aiChildMax);
    await prefs.setInt('aiGrandchildMin', aiGrandchildMin);
    await prefs.setInt('aiGrandchildMax', aiGrandchildMax);
    await prefs.setString('aiModelTier', aiModelTier);
    notifyListeners();
  }

  /// 累計使用量を永続化
  Future<void> _saveUsageTotals() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('totalInputTokens', totalInputTokens);
    await prefs.setInt('totalOutputTokens', totalOutputTokens);
    await prefs.setDouble('totalCostUsd', totalCostUsd);
  }

  /// 累計使用量をリセット
  Future<void> resetUsageTotals() async {
    totalInputTokens = 0;
    totalOutputTokens = 0;
    totalCostUsd = 0.0;
    await _saveUsageTotals();
    notifyListeners();
  }

  /// 環境変数（dart-define）由来のデフォルト Gemini API キー
  static const String _envGeminiApiKey =
      String.fromEnvironment('GEMINI_API_KEY', defaultValue: '');

  Future<void> _loadGeminiApiKey() async {
    final prefs = await SharedPreferences.getInstance();
    _geminiApiKey = prefs.getString('gemini_api_key');
    // ユーザー設定が空なら環境変数のキーを使う
    if ((_geminiApiKey ?? '').isEmpty && _envGeminiApiKey.isNotEmpty) {
      _geminiApiKey = _envGeminiApiKey;
    }
  }

  /// Flashモデル一覧（優先順でフォールバック）
  static const List<String> _flashModels = [
    'gemini-2.5-flash',
    'gemini-2.0-flash',
  ];
  /// Proモデル一覧（優先順でフォールバック）
  static const List<String> _proModels = [
    'gemini-2.5-pro',
    'gemini-1.5-pro',
  ];

  /// 現在選択中のtierに対応するモデル一覧
  List<String> get _geminiModels =>
      aiModelTier == 'pro' ? _proModels : _flashModels;

  // ── 開発者モード ──────────────────────────────────────────────────────────
  bool _developerMode = false;
  bool get developerMode => _developerMode;

  /// グローバルAPIキー（開発者が全ユーザー向けに設定）
  String? _globalGeminiApiKey;
  String? get globalGeminiApiKey => _globalGeminiApiKey;

  /// 問い合わせ先メールアドレス（開発者が設定）
  String _inquiryEmail = '';
  String get inquiryEmail => _inquiryEmail;

  /// 開発者モードを有効化（永続化）
  Future<bool> activateDeveloperMode(String password) async {
    if (password == 'Darksan114514') {
      _developerMode = true;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('developer_mode', true);
      await _loadDeveloperSettings();
      notifyListeners();
      return true;
    }
    return false;
  }

  void deactivateDeveloperMode() {
    _developerMode = false;
    SharedPreferences.getInstance()
        .then((p) => p.setBool('developer_mode', false));
    notifyListeners();
  }

  Future<void> _loadDeveloperModeState() async {
    final prefs = await SharedPreferences.getInstance();
    _developerMode = prefs.getBool('developer_mode') ?? false;
    if (_developerMode) await _loadDeveloperSettings();
  }

  Future<void> _loadDeveloperSettings() async {
    final prefs = await SharedPreferences.getInstance();
    _globalGeminiApiKey = prefs.getString('global_gemini_api_key') ?? '';
    _inquiryEmail = prefs.getString('inquiry_email') ?? '';
  }

  Future<void> setGlobalGeminiApiKey(String key) async {
    _globalGeminiApiKey = key.trim();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('global_gemini_api_key', _globalGeminiApiKey!);
    // Firestoreにも保存（グローバル設定）
    if (_firebaseEnabled && _idToken != null) {
      try {
        final url = '$_firestoreBaseUrl/admin/settings';
        await http.patch(
          Uri.parse('$url?updateMask.fieldPaths=globalGeminiApiKey'),
          headers: {
            'Authorization': 'Bearer $_idToken',
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'fields': {
              'globalGeminiApiKey': {'stringValue': _globalGeminiApiKey!},
            },
          }),
        );
      } catch (e) {
        debugPrint('グローバルAPIキー保存エラー: $e');
      }
    }
    notifyListeners();
  }

  Future<void> setInquiryEmail(String email) async {
    _inquiryEmail = email.trim();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('inquiry_email', _inquiryEmail);
    // Firestoreにも保存
    if (_firebaseEnabled && _idToken != null) {
      try {
        final url = '$_firestoreBaseUrl/admin/settings';
        await http.patch(
          Uri.parse('$url?updateMask.fieldPaths=inquiryEmail'),
          headers: {
            'Authorization': 'Bearer $_idToken',
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'fields': {
              'inquiryEmail': {'stringValue': _inquiryEmail},
            },
          }),
        );
      } catch (e) {
        debugPrint('問い合わせメール保存エラー: $e');
      }
    }
    notifyListeners();
  }

  /// 問い合わせ先メールを全ユーザー向けにFirestoreから取得
  Future<void> loadInquiryEmailFromCloud() async {
    final prefs = await SharedPreferences.getInstance();
    // まずローカルキャッシュをロード
    _inquiryEmail = prefs.getString('inquiry_email') ?? '';
    if (!_firebaseEnabled || _idToken == null) return;
    try {
      final url = '$_firestoreBaseUrl/admin/settings';
      final res = await http.get(
        Uri.parse(url),
        headers: {'Authorization': 'Bearer $_idToken'},
      );
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final fields = data['fields'] as Map<String, dynamic>?;
        if (fields != null) {
          final email = _firestoreStr(fields['inquiryEmail']);
          if (email != null && email.isNotEmpty) {
            _inquiryEmail = email;
            await prefs.setString('inquiry_email', _inquiryEmail);
          }
          // グローバルAPIキーも取得
          final globalKey = _firestoreStr(fields['globalGeminiApiKey']);
          if (globalKey != null && globalKey.isNotEmpty) {
            _globalGeminiApiKey = globalKey;
            await prefs.setString('global_gemini_api_key', _globalGeminiApiKey!);
            // ユーザー自身のAPIキーが未設定の場合、グローバルキーを使用
            if ((_geminiApiKey ?? '').isEmpty) {
              _geminiApiKey = _globalGeminiApiKey;
            }
          }
        }
        notifyListeners();
      }
    } catch (e) {
      debugPrint('クラウド設定取得エラー: $e');
    }
  }

  /// 開発者モード：全グループの一覧を取得
  Future<List<Map<String, dynamic>>> fetchAllGroups() async {
    if (!_developerMode || !_firebaseEnabled || _idToken == null) return [];
    try {
      final url = '$_firestoreBaseUrl/groups';
      final res = await http.get(
        Uri.parse(url),
        headers: {'Authorization': 'Bearer $_idToken'},
      );
      if (res.statusCode != 200) return [];
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final docs = data['documents'] as List<dynamic>? ?? [];
      final result = <Map<String, dynamic>>[];
      for (final doc in docs) {
        final name = doc['name'] as String?;
        final updateTime = doc['updateTime'] as String?;
        final createTime = doc['createTime'] as String?;
        if (name != null) {
          final groupId = name.split('/').last;
          result.add({
            'groupId': groupId,
            'updateTime': updateTime,
            'createTime': createTime,
          });
        }
      }
      return result;
    } catch (e) {
      debugPrint('全グループ取得エラー: $e');
      return [];
    }
  }

  /// 開発者モード：指定グループの全ページを取得
  Future<List<Map<String, dynamic>>> fetchGroupPages(String groupId) async {
    if (!_developerMode || !_firebaseEnabled || _idToken == null) return [];
    try {
      final url = '$_firestoreBaseUrl/groups/$groupId/pages';
      final res = await http.get(
        Uri.parse(url),
        headers: {'Authorization': 'Bearer $_idToken'},
      );
      if (res.statusCode != 200) return [];
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final docs = data['documents'] as List<dynamic>? ?? [];
      final result = <Map<String, dynamic>>[];
      for (final doc in docs) {
        try {
          final fields = doc['fields'] as Map<String, dynamic>;
          final jsonStr = _firestoreStr(fields['json']);
          final updateTime = doc['updateTime'] as String?;
          if (jsonStr == null) continue;
          final pageData = jsonDecode(jsonStr) as Map<String, dynamic>;
          result.add({
            'pageId': pageData['id'],
            'pageName': pageData['name'],
            'nodeCount': (pageData['nodes'] as List?)?.length ?? 0,
            'updateTime': updateTime,
            'groupId': groupId,
          });
        } catch (_) {}
      }
      return result;
    } catch (e) {
      debugPrint('グループページ取得エラー: $e');
      return [];
    }
  }

  /// 開発者モード：指定グループ・ページを削除
  Future<bool> adminDeletePage(String groupId, String pageId) async {
    if (!_developerMode || !_firebaseEnabled || _idToken == null) return false;
    try {
      final url = '$_firestoreBaseUrl/groups/$groupId/pages/$pageId';
      final res = await http.delete(
        Uri.parse(url),
        headers: {'Authorization': 'Bearer $_idToken'},
      );
      return res.statusCode == 200 || res.statusCode == 204;
    } catch (e) {
      debugPrint('管理者削除エラー: $e');
      return false;
    }
  }

  // ── 問い合わせ機能 ────────────────────────────────────────────────────────

  /// ユーザーが問い合わせを送信する
  /// Firestore REST API: inquiries コレクションに問い合わせを保存
  /// ルール allow write: if true なので認証トークン不要
  Future<String?> sendInquiry(String message) async {
    if (message.trim().isEmpty) return null;

    final prefs = await SharedPreferences.getInstance();
    // UIDはローカル保存されたものを使う（匿名認証の有無に依存しない）
    String uid = _uid ?? prefs.getString('firebase_uid') ?? '';
    if (uid.isEmpty) {
      uid = _uuid.v4(); // 匿名UIDを生成してローカルに保存
      await prefs.setString('firebase_uid', uid);
    }
    final msgId = _uuid.v4();
    final now = DateTime.now().toIso8601String();

    // ローカルにも保存
    final existing = prefs.getString('my_inquiries') ?? '[]';
    final list = (jsonDecode(existing) as List<dynamic>)
        .cast<Map<String, dynamic>>();
    list.add({
      'id': msgId,
      'message': message.trim(),
      'timestamp': now,
      'reply': '',
      'replyTimestamp': '',
      'status': 'open',
    });
    await prefs.setString('my_inquiries', jsonEncode(list));

    // Firestore REST API: POST でドキュメント作成
    // 認証トークンを取得してから送信（ルールが request.auth != null の場合に対応）
    try {
      if (!_firebaseEnabled || _idToken == null) await _initFirebase();
      await _ensureFreshToken();
    } catch (_) {}

    final url = '$_firestoreBaseUrl/inquiries?documentId=$msgId';
    try {
      final res = await http.post(
        Uri.parse(url),
        headers: {
          'Content-Type': 'application/json',
          if (_idToken != null) 'Authorization': 'Bearer $_idToken',
        },
        body: jsonEncode({
          'fields': {
            'uid':            {'stringValue': uid},
            'message':        {'stringValue': message.trim()},
            'timestamp':      {'stringValue': now},
            'reply':          {'stringValue': ''},
            'replyTimestamp': {'stringValue': ''},
            'status':         {'stringValue': 'open'},
          },
        }),
      ).timeout(const Duration(seconds: 15));
      if (res.statusCode == 200 || res.statusCode == 201) {
        debugPrint('問い合わせ送信完了: $msgId');
      } else {
        final code = res.statusCode;
        final body = res.body;
        debugPrint('問い合わせ送信失敗: $code $body');
        throw Exception('送信失敗 (HTTP $code): $body');
      }
    } catch (e) {
      debugPrint('問い合わせ送信エラー: $e');
      rethrow;
    }
    return msgId;
  }

  /// ユーザー自身の問い合わせを削除（ローカル＋Firestore）

  /// 自分が送った問い合わせ一覧を取得（ローカルキャッシュ＋Firestoreマージ）
  Future<List<Map<String, dynamic>>> fetchMyInquiries() async {
    final prefs = await SharedPreferences.getInstance();
    final existing = prefs.getString('my_inquiries') ?? '[]';
    final localList = (jsonDecode(existing) as List<dynamic>)
        .cast<Map<String, dynamic>>();

    // Firebase未初期化なら初期化してトークンを取得
    if (!_firebaseEnabled || _idToken == null) {
      try { await _initFirebase(); } catch (_) {}
    }
    if (!_firebaseEnabled || _idToken == null) return localList.reversed.toList();

    try {
      await _ensureFreshToken();
      final updated = <Map<String, dynamic>>[];
      for (final local in localList) {
        final msgId = local['id'] as String;
        final url = '$_firestoreBaseUrl/inquiries/$msgId';
        final res = await http.get(
          Uri.parse(url),
          headers: {'Authorization': 'Bearer $_idToken'},
        );
        if (res.statusCode == 200) {
          final data = jsonDecode(res.body) as Map<String, dynamic>;
          final fields = data['fields'] as Map<String, dynamic>? ?? {};
          updated.add({
            'id': msgId,
            'message': _firestoreStr(fields['message']) ?? local['message'],
            'timestamp': _firestoreStr(fields['timestamp']) ?? local['timestamp'],
            'reply': _firestoreStr(fields['reply']) ?? '',
            'replyTimestamp': _firestoreStr(fields['replyTimestamp']) ?? '',
            'status': _firestoreStr(fields['status']) ?? 'open',
          });
        } else {
          updated.add(local);
        }
      }
      await prefs.setString('my_inquiries', jsonEncode(updated));
      return updated.reversed.toList();
    } catch (e) {
      debugPrint('問い合わせ取得エラー: $e');
      return localList.reversed.toList();
    }
  }

  /// 開発者専用：全ユーザーの問い合わせ一覧を取得
  Future<List<Map<String, dynamic>>> fetchAllInquiries() async {
    if (!_developerMode) return [];
    // Firebase未初期化なら初期化してトークンを取得
    if (!_firebaseEnabled || _idToken == null) {
      try { await _initFirebase(); } catch (_) {}
    }
    try { await _ensureFreshToken(); } catch (_) {}

    final url = '$_firestoreBaseUrl/inquiries';
    final res = await http.get(
      Uri.parse(url),
      headers: {
        'Content-Type': 'application/json',
        if (_idToken != null) 'Authorization': 'Bearer $_idToken',
      },
    );
    debugPrint('fetchAllInquiries: HTTP ${res.statusCode}');
    if (res.statusCode == 401 || res.statusCode == 403) {
      // トークンを再取得してリトライ
      try {
        await _ensureFreshToken();
        final retry = await http.get(
          Uri.parse(url),
          headers: {
            'Content-Type': 'application/json',
            if (_idToken != null) 'Authorization': 'Bearer $_idToken',
          },
        );
        debugPrint('fetchAllInquiries retry: HTTP ${retry.statusCode}');
        if (retry.statusCode != 200) {
          throw Exception('Firestore読み取りエラー (HTTP ${retry.statusCode}): ${retry.body}');
        }
        return _parseInquiriesDocs(retry.body);
      } catch (e) {
        throw Exception('問い合わせ取得失敗: $e');
      }
    }
    try {
      if (res.statusCode != 200) {
        throw Exception('Firestore読み取りエラー (HTTP \${res.statusCode}): \${res.body}');
      }
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final docs = data['documents'] as List<dynamic>? ?? [];
      final result = <Map<String, dynamic>>[];
      for (final doc in docs) {
        try {
          final docName = doc['name'] as String;
          final msgId = docName.split('/').last;
          final fields = doc['fields'] as Map<String, dynamic>? ?? {};
          result.add({
            'id': msgId,
            'uid': _firestoreStr(fields['uid']) ?? '',
            'message': _firestoreStr(fields['message']) ?? '',
            'timestamp': _firestoreStr(fields['timestamp']) ?? '',
            'reply': _firestoreStr(fields['reply']) ?? '',
            'replyTimestamp': _firestoreStr(fields['replyTimestamp']) ?? '',
            'status': _firestoreStr(fields['status']) ?? 'open',
          });
        } catch (_) {}
      }
      result.sort((a, b) =>
          (b['timestamp'] as String).compareTo(a['timestamp'] as String));
      return result;
    } catch (e) {
      debugPrint('全問い合わせ取得エラー: $e');
      rethrow; // UIでエラーを表示するためrethrow
    }
  }

  /// Firestore inquiriesドキュメント一覧をパース
  List<Map<String, dynamic>> _parseInquiriesDocs(String body) {
    final data = jsonDecode(body) as Map<String, dynamic>;
    final docs = data['documents'] as List<dynamic>? ?? [];
    final result = <Map<String, dynamic>>[];
    for (final doc in docs) {
      try {
        final docName = doc['name'] as String;
        final msgId = docName.split('/').last;
        final fields = doc['fields'] as Map<String, dynamic>? ?? {};
        result.add({
          'id': msgId,
          'uid': _firestoreStr(fields['uid']) ?? '',
          'message': _firestoreStr(fields['message']) ?? '',
          'timestamp': _firestoreStr(fields['timestamp']) ?? '',
          'reply': _firestoreStr(fields['reply']) ?? '',
          'replyTimestamp': _firestoreStr(fields['replyTimestamp']) ?? '',
          'status': _firestoreStr(fields['status']) ?? 'open',
        });
      } catch (_) {}
    }
    result.sort((a, b) =>
        (b['timestamp'] as String).compareTo(a['timestamp'] as String));
    return result;
  }

  /// 開発者専用：問い合わせに返信する
  Future<bool> replyToInquiry(String msgId, String replyText) async {
    if (!_developerMode) return false;
    try {
      if (_firebaseEnabled && _idToken == null) await _ensureFreshToken();
      final now = DateTime.now().toIso8601String();
      final url = '$_firestoreBaseUrl/inquiries/$msgId'
          '?updateMask.fieldPaths=reply'
          '&updateMask.fieldPaths=replyTimestamp'
          '&updateMask.fieldPaths=status';
      final res = await http.patch(
        Uri.parse(url),
        headers: {
          if (_idToken != null) 'Authorization': 'Bearer $_idToken',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'fields': {
            'reply':          {'stringValue': replyText.trim()},
            'replyTimestamp': {'stringValue': now},
            'status':         {'stringValue': 'replied'},
          },
        }),
      );
      return res.statusCode == 200;
    } catch (e) {
      debugPrint('返信エラー: $e');
      return false;
    }
  }

  /// 開発者専用：問い合わせを削除
  Future<bool> deleteInquiry(String msgId) async {
    if (!_developerMode) return false;
    try {
      if (_firebaseEnabled && _idToken == null) await _ensureFreshToken();
      final url = '$_firestoreBaseUrl/inquiries/$msgId';
      final res = await http.delete(
        Uri.parse(url),
        headers: {
          if (_idToken != null) 'Authorization': 'Bearer $_idToken',
        },
      );
      return res.statusCode == 200 || res.statusCode == 204;
    } catch (e) {
      return false;
    }
  }

  Future<bool> deleteMyInquiry(String msgId) async {
    // ローカルから削除
    final prefs = await SharedPreferences.getInstance();
    final existing = prefs.getString('my_inquiries') ?? '[]';
    final list = (jsonDecode(existing) as List<dynamic>)
        .cast<Map<String, dynamic>>();
    list.removeWhere((e) => e['id'] == msgId);
    await prefs.setString('my_inquiries', jsonEncode(list));

    // Firestoreからも削除（ベストエフォート）
    try {
      await _ensureFreshToken();
      final url = '$_firestoreBaseUrl/inquiries/$msgId';
      final res = await http.delete(
        Uri.parse(url),
        headers: {
          if (_idToken != null) 'Authorization': 'Bearer $_idToken',
        },
      );
      debugPrint('Firestore削除: ${res.statusCode}');
    } catch (e) {
      debugPrint('自分の問い合わせ削除エラー: $e');
    }
    return true; // ローカル削除は成功
  }

  /// Gemini API にプロンプトを送信してテキスト回答を取得
  Future<String> askGemini(String prompt, {int retryCount = 0, int modelIndex = 0}) async {
    if (!hasGeminiKey) throw Exception('Gemini APIキーが設定されていません');

    final models = _geminiModels;
    final model = modelIndex < models.length
        ? models[modelIndex]
        : models.last;
    final url = 'https://generativelanguage.googleapis.com/v1beta/models/'
        '$model:generateContent?key=$_geminiApiKey';

    debugPrint('Gemini API リクエスト: model=$model, tier=$aiModelTier, retry=$retryCount');

    // Pro(思考モデル)は maxOutputTokens を大きく取る
    final isProTier = aiModelTier == 'pro';
    final maxTokens = isProTier ? 8192 : 2048;

    final http.Response res;
    try {
      res = await http.post(
        Uri.parse(url),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'contents': [{'parts': [{'text': prompt}]}],
          'generationConfig': {
            'temperature': 0.7,
            'maxOutputTokens': maxTokens,
          },
        }),
      ).timeout(Duration(seconds: isProTier ? 120 : 30));
    } on TimeoutException {
      if (modelIndex + 1 < models.length) {
        debugPrint('Gemini タイムアウト ($model) → 次のモデルへフォールバック');
        return askGemini(prompt, retryCount: retryCount, modelIndex: modelIndex + 1);
      }
      throw Exception('Gemini API: 接続がタイムアウトしました。ネットワークを確認してください');
    }

    if (res.statusCode == 404) {
      debugPrint('Gemini 404 ($model) → 次のモデルへフォールバック');
      if (modelIndex + 1 < models.length) {
        return askGemini(prompt, retryCount: retryCount, modelIndex: modelIndex + 1);
      }
      throw Exception('Gemini API: 利用可能なモデルが見つかりません。APIキーを確認してください');
    }
    if (res.statusCode == 429) {
      if (retryCount < 3) {
        final wait = Duration(seconds: 3 + retryCount * 5);
        debugPrint('Gemini 429 → ${wait.inSeconds}秒後にリトライ (${retryCount + 1}/3)');
        await Future.delayed(wait);
        return askGemini(prompt, retryCount: retryCount + 1, modelIndex: modelIndex);
      }
      throw Exception('APIのレート制限です。しばらく待ってから再試行してください');
    }
    if (res.statusCode == 403) {
      throw Exception('Gemini API: APIキーが無効か、Generative Language APIが有効化されていません');
    }
    if (res.statusCode != 200) {
      debugPrint('Gemini API エラー: ${res.statusCode} ${res.body}');
      if (res.statusCode == 400) {
        String detail = '';
        try {
          final errData = jsonDecode(res.body) as Map<String, dynamic>;
          final errMsg = errData['error']?['message'] as String?;
          if (errMsg != null) detail = '\n詳細: $errMsg';
        } catch (_) {}
        throw Exception('Gemini API: リクエスト形式エラー (400)$detail');
      }
      if (res.statusCode >= 500 && retryCount < 2) {
        await Future.delayed(Duration(seconds: 2 + retryCount * 3));
        return askGemini(prompt, retryCount: retryCount + 1, modelIndex: modelIndex);
      }
      throw Exception('Gemini API エラー: ${res.statusCode}');
    }

    final data = jsonDecode(res.body) as Map<String, dynamic>;
    final candidates = data['candidates'] as List<dynamic>?;
    if (candidates == null || candidates.isEmpty) {
      throw Exception('Gemini: 回答がありません');
    }

    // ── 使用量を記録 ──
    final usage = data['usageMetadata'] as Map<String, dynamic>?;
    int inT = 0, outT = 0;
    if (usage != null) {
      inT = (usage['promptTokenCount'] as num?)?.toInt() ?? 0;
      outT = (usage['candidatesTokenCount'] as num?)?.toInt() ?? 0;
    } else {
      inT = (prompt.length * 0.5).round();
    }
    final cost = calcCostUsd(aiModelTier, inT, outT);
    lastInputTokens = inT;
    lastOutputTokens = outT;
    lastCostUsd = cost;
    totalInputTokens += inT;
    totalOutputTokens += outT;
    totalCostUsd += cost;
    _saveUsageTotals();

    // Pro版: finishReasonとcontentのnullチェック
    final firstCandidate = candidates[0] as Map<String, dynamic>?;
    if (firstCandidate == null) throw Exception('Gemini: 候補がありません');

    final finishReason = firstCandidate['finishReason'] as String?;
    if (finishReason == 'SAFETY') {
      throw Exception('Gemini: 安全フィルターにより応答がブロックされました。プロンプトを変更してください');
    }
    if (finishReason == 'RECITATION') {
      throw Exception('Gemini: 著作権保護のため応答がブロックされました');
    }

    final content = firstCandidate['content'] as Map<String, dynamic>?;
    if (content == null) {
      throw Exception('Gemini: 応答コンテンツがありません（finishReason: $finishReason）');
    }
    final parts = content['parts'] as List<dynamic>?;
    if (parts == null || parts.isEmpty) {
      if (finishReason == 'MAX_TOKENS') {
        throw Exception('Gemini Pro: トークン上限に達しました。Flash モデルをお試しください');
      }
      throw Exception('Gemini: 回答がありません (finishReason: $finishReason)');
    }

    // 思考ログ (thought: true) を除外
    final answerParts = parts.where((p) {
      final map = p as Map<String, dynamic>;
      return (map['thought'] as bool? ?? false) == false;
    }).toList();

    final answer = answerParts
        .map((p) => (p as Map<String, dynamic>)['text'] as String? ?? '')
        .join('\n')
        .trim();

    if (answer.isEmpty) {
      if (aiModelTier == 'pro' && modelIndex == 0) {
        debugPrint('Gemini Pro: 回答が空 → Flash にフォールバック');
        final savedTier = aiModelTier;
        aiModelTier = 'flash';
        try {
          return await askGemini(prompt, retryCount: 0, modelIndex: 0);
        } finally {
          aiModelTier = savedTier;
        }
      }
      throw Exception('Gemini Pro: 思考トークンが枯渇し回答を生成できませんでした。\nFlash モデルに切り替えてください');
    }
    return answer;
  }

  /// AI: ノードに説明文を追加（同一ノードのメモとして展開）
  Future<void> aiExplainNode(String nodeId) async {
    final node = currentPage.nodes[nodeId];
    if (node == null) return;
    final raw = await askGemini(
        '「${node.title}」について3〜5文で簡潔に説明してください。\n'
        '【重要】\n'
        '・「はい」「承知しました」「もちろん」などの冒頭の挨拶は一切不要です\n'
        '・説明文だけを直接書いてください\n'
        '・各文は句点（。）で終わらせてください\n'
        '・改行は文の区切り（句点の直後）だけに入れてください');
    // 文末（。）で改行を整える
    final answer = _formatExplanationText(raw);
    _pushUndo();
    // 幅を300に広げてメモとして展開
    currentPage.nodes[nodeId] = node.copyWith(
      memoText: answer,
      contentType: NodeContentType.memo,
      width: 300.0,
    );
    _saveToStorage();
    notifyListeners();
  }

  /// 説明文を句点ごとに改行して読みやすく整形
  static String _formatExplanationText(String raw) {
    // 連続空白・余計な改行を除去
    var text = raw
        .replaceAll(RegExp(r'[ \t]+'), ' ')
        .replaceAll(RegExp(r'\n{2,}'), '\n')
        .trim();
    // 句点の直後に改行を挿入（すでに改行がある場合は重複しない）
    text = text.replaceAllMapped(
      RegExp(r'。(?!\n)'),
      (m) => '。\n',
    );
    // 最後の余分な改行を除去
    return text.trimRight();
  }

  /// AI: タイトルから子ノードを複数作成（設定に基づく深さ・数）
  Future<void> aiGenerateChildren(String nodeId) async {
    final node = currentPage.nodes[nodeId];
    if (node == null) return;

    final cMin = aiChildMin.clamp(1, 50);
    final cMax = aiChildMax.clamp(cMin, 50);

    final answer = await askGemini(
        '「${node.title}」を構成する具体的な要素・項目・対象を$cMin〜$cMax個列挙してください。\n'
        '\n'
        '【ルール】\n'
        '- 抽象的な分類名（例: "歴史", "種類", "特徴"）ではなく、具体的な固有名詞・実例・アイテム名を出すこと\n'
        '- 例: 「日本の城」→「姫路城」「松本城」「熊本城」（×「天守閣の構造」「立地」）\n'
        '- 例: 「Flutterパッケージ」→「provider」「riverpod」「dio」（×「状態管理」「HTTP通信」）\n'
        '- 例: 「JavaScriptフレームワーク」→「React」「Vue」「Svelte」「Angular」\n'
        '- 各項目は20文字以内\n'
        '- 1行ずつ箇条書き、先頭の記号や番号は付けない\n'
        '- 説明や補足は一切不要、項目名だけ\n'
        '- 重複や類似項目は避け、可能な限り多様性を持たせる');
    final lines = answer.split('\n')
        .map((l) => l.replaceAll(RegExp(r'^[\-\*・●▶\d.、\s]+'), '').trim())
        .where((l) => l.isNotEmpty && l.length < 40)
        .toList();
    if (lines.isEmpty) return;

    // 子ノードの仮データを作成
    final childTempNodes = <MindMapNode>[];
    for (final title in lines) {
      childTempNodes.add(MindMapNode(
        id: _uuid.v4(),
        title: title,
        position: Offset.zero,
        color: _childColor(),
      ));
    }

    // ── 孫ノード生成が必要な場合は先にすべてのタイトルを取得 ──
    // childIndex → 孫ノード仮データリスト
    final Map<int, List<MindMapNode>> grandchildMap = {};
    if (aiDepth >= 2) {
      final gMin = aiGrandchildMin.clamp(1, 50);
      final gMax = aiGrandchildMax.clamp(gMin, 50);
      for (int i = 0; i < childTempNodes.length; i++) {
        try {
          final gcAnswer = await askGemini(
              '「${childTempNodes[i].title}」を構成する具体的な要素・項目・対象を$gMin〜$gMax個列挙してください。\n'
              '\n'
              '【ルール】\n'
              '- 抽象的な分類名ではなく、具体的な固有名詞・実例・アイテム名を出すこと\n'
              '- 各項目は20文字以内\n'
              '- 1行ずつ箇条書き、先頭の記号や番号は付けない\n'
              '- 説明や補足は一切不要、項目名だけ\n'
              '- 重複や類似項目は避け、可能な限り多様性を持たせる');
          final gcLines = gcAnswer.split('\n')
              .map((l) => l.replaceAll(RegExp(r'^[\-\*・●▶\d.、\s]+'), '').trim())
              .where((l) => l.isNotEmpty && l.length < 40)
              .toList();
          if (gcLines.isNotEmpty) {
            grandchildMap[i] = gcLines.map((t) => MindMapNode(
              id: _uuid.v4(),
              title: t,
              position: Offset.zero,
              color: _childColor(),
            )).toList();
          }
        } catch (e) {
          debugPrint('孫ノード取得エラー (${childTempNodes[i].title}): $e');
        }
      }
    }

    // ── 各子ノードに必要な縦スペースを計算（子自身 vs 孫グループ） ──
    const gap = 16.0;
    final slotHeights = <double>[]; // 子ノードごとの占有高さ
    for (int i = 0; i < childTempNodes.length; i++) {
      final childH = childTempNodes[i].visualHeight;
      final gcNodes = grandchildMap[i];
      if (gcNodes != null && gcNodes.isNotEmpty) {
        double gcTotalH = 0;
        for (final gc in gcNodes) {
          gcTotalH += gc.visualHeight;
        }
        gcTotalH += gap * (gcNodes.length - 1);
        // この子ノードが占有するスロット = 子自身か孫グループの大きい方
        slotHeights.add(gcTotalH > childH ? gcTotalH : childH);
      } else {
        slotHeights.add(childH);
      }
    }

    // 全スロットの合計高さ
    double totalH = 0;
    for (final h in slotHeights) {
      totalH += h;
    }
    totalH += gap * (slotHeights.length - 1);

    // ── 配置 ──
    _pushUndo();
    final childX = node.position.dx + node.width + 80;
    final parentCenterY = node.position.dy + node.visualHeight / 2;
    double slotY = (parentCenterY - totalH / 2).clamp(0.0, 20000.0);

    for (int i = 0; i < childTempNodes.length; i++) {
      final slotH = slotHeights[i];
      // 子ノードはスロットの縦中央に配置
      final childVH = childTempNodes[i].visualHeight;
      final childY = slotY + (slotH - childVH) / 2;
      final childPos = Offset(childX, childY.clamp(0.0, 20000.0));
      final child = childTempNodes[i].copyWith(position: childPos);
      currentPage.nodes[child.id] = child;
      currentPage.connections.add(NodeConnection(
        fromId: nodeId,
        fromAnchor: AnchorDirection.east,
        toId: child.id,
        toAnchor: AnchorDirection.west,
      ));

      // 孫ノードを配置（スロットの縦中央にグループ全体を配置）
      final gcNodes = grandchildMap[i];
      if (gcNodes != null && gcNodes.isNotEmpty) {
        double gcTotalH = 0;
        for (final gc in gcNodes) {
          gcTotalH += gc.visualHeight;
        }
        gcTotalH += gap * (gcNodes.length - 1);

        final gcX = childPos.dx + child.width + 80;
        final gcStartY = (slotY + (slotH - gcTotalH) / 2).clamp(0.0, 20000.0);
        double gcY = gcStartY;
        for (final gcTemp in gcNodes) {
          final gc = gcTemp.copyWith(position: Offset(gcX, gcY));
          currentPage.nodes[gc.id] = gc;
          currentPage.connections.add(NodeConnection(
            fromId: child.id,
            fromAnchor: AnchorDirection.east,
            toId: gc.id,
            toAnchor: AnchorDirection.west,
          ));
          gcY += gc.visualHeight + gap;
        }
      }

      slotY += slotH + gap;
    }
    _saveToStorage();
    notifyListeners();
  }

  /// AI: カスタムプロンプトの回答を子ノードとして追加
  Future<void> aiCustomPrompt(String nodeId, String userPrompt) async {
    final node = currentPage.nodes[nodeId];
    if (node == null) return;
    final ctx =
        '対象: 「${node.title}」\n\nユーザーの質問: $userPrompt\n\n'
        '【重要】「はい」「承知しました」「もちろん」などの冒頭の挨拶は不要です。'
        '回答だけを直接書いてください。';
    final answer = await askGemini(ctx);
    _pushUndo();
    // 同一ノードのメモとして追記（既存メモがあれば改行で連結）
    final existing = (node.memoText ?? '').trim();
    final newMemo = existing.isEmpty
        ? answer
        : '$existing\n\n【$userPrompt】\n$answer';
    currentPage.nodes[nodeId] = node.copyWith(
      memoText: newMemo,
      contentType: NodeContentType.memo,
    );
    _saveToStorage();
    notifyListeners();
  }

  /// 親ノードの真下に付箋ノードを置く位置を返す（重なり回避付き）
  Offset _findBelowPosition(MindMapNode parent, {double childWidth = 240.0}) {
    const gap = 16.0;
    // 親ノードの中央X、真下Y を基準に
    final baseX = parent.position.dx + (parent.width - childWidth) / 2;
    double baseY = parent.position.dy + parent.visualHeight + gap;

    // 既に真下に付箋があれば、さらに下にずらす
    for (final c in currentPage.connections) {
      if (c.fromId == parent.id &&
          c.fromAnchor == AnchorDirection.south) {
        final existing = currentPage.nodes[c.toId];
        if (existing != null) {
          final bottom = existing.position.dy + existing.visualHeight + gap;
          if (bottom > baseY) baseY = bottom;
        }
      }
    }

    // 他ノードとの重なりを回避（最大10回）
    Offset candidate = Offset(baseX, baseY);
    for (int i = 0; i < 10; i++) {
      bool overlap = false;
      for (final n in currentPage.nodes.values) {
        if (n.id == parent.id) continue;
        if (_nodesOverlap(candidate, childWidth, 42.0, n, gap)) {
          overlap = true;
          candidate = Offset(candidate.dx,
              (n.position.dy + n.visualHeight + gap).clamp(0.0, 20000.0));
          break;
        }
      }
      if (!overlap) break;
    }
    return candidate;
  }

  /// 親ノードの右側に空きスペースを探して子ノードの位置を返す
  Offset _findChildPosition(MindMapNode parent, {double childWidth = 200.0, double childHeight = 42.0}) {
    const gap = 20.0;
    final baseX = parent.position.dx + parent.width + 80;
    double baseY = parent.position.dy;
    // 既存の子ノードの最下部を求める（visualHeightを考慮）
    for (final c in currentPage.connections) {
      if (c.fromId == parent.id) {
        final child = currentPage.nodes[c.toId];
        if (child != null) {
          final bottom = child.position.dy + child.visualHeight + gap;
          if (bottom > baseY) baseY = bottom;
        }
      }
    }
    // 他のノードとの重なりを回避
    Offset candidate = Offset(baseX, baseY);
    for (int i = 0; i < 30; i++) {
      bool overlap = false;
      for (final n in currentPage.nodes.values) {
        if (_nodesOverlap(candidate, childWidth, childHeight, n, gap)) {
          overlap = true;
          candidate = Offset(candidate.dx,
              (n.position.dy + n.visualHeight + gap).clamp(gap, 20000.0 - childHeight - gap));
          break;
        }
      }
      if (!overlap) break;
    }
    return candidate;
  }

  // YouTube再生位置記憶 (videoId → seconds)
  final Map<String, double> _videoPositions = {};
  String? _lastWatchedVideoId;

  List<MindMapPage> get pages => List.unmodifiable(_pages);
  int get currentPageIndex => _currentPageIndex;
  MindMapPage get currentPage => _pages[_currentPageIndex];
  Map<String, MindMapNode> get nodes => Map.unmodifiable(currentPage.nodes);
  List<NodeConnection> get connections =>
      List.unmodifiable(currentPage.connections);
  String? get selectedNodeId => _selectedNodeId;
  MindMapNode? get selectedNode =>
      _selectedNodeId != null ? currentPage.nodes[_selectedNodeId] : null;

  MindMapProvider() {
    _loadFromStorage().then((_) => _generateAllMissingThumbnails());
    _loadFontSettings();
    _loadGeneratedIds();
    _loadVideoPositions();
    _loadGeminiApiKey();
    _loadAiSettings();
    _loadChannelFilterSettings();
    _loadChannelQueues();
    _loadAutoSyncPageIds();
    _loadNamedGroups();
    _loadDeveloperModeState();
    _loadJoinedGroups();
    loadDisplayName();
    _initFirebase().then((_) => loadInquiryEmailFromCloud());
  }

  // ── Firebase REST API 実装 ──────────────────────────────────────────────────

  // ── Firebase 同期メソッド ─────────────────────────────────────────────────

  /// 起動時にFirebase匿名認証を行う（グループ参加は別途）
  Future<void> _initFirebase() async {
    if (_firestoreProjectId.isEmpty || _authApiKey.isEmpty) {
      debugPrint('Firebase未設定 → オフラインモード');
      return;
    }
    try {
      await _signInAnonymously();
      _firebaseEnabled = true;
      // 保存済みグループIDがあれば復元（自動同期はしない）
      final prefs = await SharedPreferences.getInstance();
      final savedGroup = prefs.getString('syncGroupId');
      if (savedGroup != null && savedGroup.isNotEmpty) {
        _syncGroupId = savedGroup;
        // 起動時にメンバーのハートビートを更新
        await _registerMember(savedGroup);
      }
    } catch (e) {
      _firebaseEnabled = false;
      debugPrint('Firebase init failed (offline): $e');
    }
  }

  Future<void> _signInAnonymously() async {
    // 保存済みリフレッシュトークンがあればそれを使う
    final prefs = await SharedPreferences.getInstance();
    final savedRefresh = prefs.getString('firebase_refresh_token');
    if (savedRefresh != null && savedRefresh.isNotEmpty) {
      final ok = await _refreshIdToken(savedRefresh);
      if (ok) return;
    }
    // なければ新規匿名ユーザー作成
    final res = await http.post(
      Uri.parse('$_authUrl?key=$_authApiKey'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'returnSecureToken': true}),
    );
    if (res.statusCode == 200) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      _idToken = data['idToken'] as String?;
      _uid     = data['localId'] as String?;
      final refresh = data['refreshToken'] as String?;
      if (refresh != null) {
        await prefs.setString('firebase_refresh_token', refresh);
      }
      if (_uid != null) {
        await prefs.setString('firebase_uid', _uid!);
      }
    } else {
      throw Exception('Auth failed: ${res.body}');
    }
  }

  /// リフレッシュトークンで新しいIDトークンを取得
  Future<bool> _refreshIdToken(String refreshToken) async {
    try {
      final res = await http.post(
        Uri.parse('https://securetoken.googleapis.com/v1/token?key=$_authApiKey'),
        headers: {'Content-Type': 'application/x-www-form-urlencoded'},
        body: 'grant_type=refresh_token&refresh_token=$refreshToken',
      );
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        _idToken = data['id_token'] as String?;
        _uid = data['user_id'] as String?;
        final newRefresh = data['refresh_token'] as String?;
        if (newRefresh != null) {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString('firebase_refresh_token', newRefresh);
        }
        return _idToken != null;
      }
    } catch (e) {
      debugPrint('Token refresh failed: $e');
    }
    return false;
  }

  /// トークンをリフレッシュしてリトライ可能にする
  Future<void> _ensureFreshToken() async {
    final prefs = await SharedPreferences.getInstance();
    final savedRefresh = prefs.getString('firebase_refresh_token');
    if (savedRefresh != null && savedRefresh.isNotEmpty) {
      await _refreshIdToken(savedRefresh);
    } else {
      await _signInAnonymously();
    }
  }

  // ── グループ管理 ──────────────────────────────────────────────────────────

  /// 新しいグループを作成してホストになる
  /// 戻り値: 他のユーザーに共有する6桁のグループコード
  Future<String> createGroup() async {
    if (!_firebaseEnabled) throw Exception('Firebase未設定');
    // 6桁英数字のグループコードを生成
    final code = _uuid.v4().replaceAll('-', '').substring(0, 6).toUpperCase();
    await _writeGroupMeta(code);
    await joinGroup(code);
    return code;
  }

  /// グループコードを入力して参加（グループIDを保存 + メンバー登録）
  /// 同じコードで再度参加しても重複しない
  Future<void> joinGroup(String groupCode) async {
    if (!_firebaseEnabled) throw Exception('Firebase未設定');
    final code = groupCode.trim().toUpperCase();
    _syncGroupId = code;
    if (!_joinedGroupIds.contains(code)) {
      _joinedGroupIds.add(code);
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('syncGroupId', code);
    await _saveJoinedGroups();
    await _registerMember(code);
    notifyListeners();
  }

  /// アクティブな同期グループを切替（参加済みのものから選択）
  Future<void> setActiveGroup(String? groupCode) async {
    if (groupCode != null && !_joinedGroupIds.contains(groupCode)) return;
    _syncGroupId = groupCode;
    final prefs = await SharedPreferences.getInstance();
    if (groupCode == null) {
      await prefs.remove('syncGroupId');
    } else {
      await prefs.setString('syncGroupId', groupCode);
    }
    notifyListeners();
  }

  /// 特定のグループから離脱（複数所属対応）
  Future<void> leaveSpecificGroup(String groupCode) async {
    final code = groupCode.trim().toUpperCase();
    _joinedGroupIds.remove(code);
    // ページ紐付けからも削除
    _pageGroupBindings.removeWhere((_, gid) => gid == code);
    if (_syncGroupId == code) {
      _syncGroupId = _joinedGroupIds.isNotEmpty ? _joinedGroupIds.first : null;
    }
    final prefs = await SharedPreferences.getInstance();
    if (_syncGroupId == null) {
      await prefs.remove('syncGroupId');
    } else {
      await prefs.setString('syncGroupId', _syncGroupId!);
    }
    await _saveJoinedGroups();
    await prefs.setString('pageGroupBindings', jsonEncode(_pageGroupBindings));
    notifyListeners();
    if (_firebaseEnabled) {
      await _unregisterMember(code);
      await _cleanupGroupIfEmpty(code);
    }
  }

  /// グループから離脱（ローカル専用に戻る）— 互換維持
  Future<void> leaveGroup() async {
    _syncTimer?.cancel();
    final leavingGroupId = _syncGroupId;
    if (leavingGroupId != null) {
      await leaveSpecificGroup(leavingGroupId);
    } else {
      _syncGroupId = null;
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('syncGroupId');
      notifyListeners();
    }
  }

  // ── グループメンバー管理 ──────────────────────────────────────────────────

  /// メンバーとしてFirestoreに登録（タイムスタンプ付き）
  Future<void> _registerMember(String groupCode) async {
    if (_idToken == null || _uid == null) return;
    try {
      final url =
          '$_firestoreBaseUrl/groups/$groupCode/members/$_uid';
      await http.patch(
        Uri.parse('$url?updateMask.fieldPaths=lastSeen&updateMask.fieldPaths=uid&updateMask.fieldPaths=displayName'),
        headers: {
          'Authorization': 'Bearer $_idToken',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'fields': {
            'uid': {'stringValue': _uid!},
            'displayName': {'stringValue': _displayName ?? '匿名'},
            'lastSeen': {'stringValue': DateTime.now().toIso8601String()},
          },
        }),
      );
      debugPrint('グループ $groupCode にメンバー登録完了: $_uid');
    } catch (e) {
      debugPrint('メンバー登録エラー: $e');
    }
  }

  /// メンバー登録を削除
  Future<void> _unregisterMember(String groupCode) async {
    if (_idToken == null || _uid == null) return;
    try {
      final url =
          '$_firestoreBaseUrl/groups/$groupCode/members/$_uid';
      await http.delete(
        Uri.parse(url),
        headers: {'Authorization': 'Bearer $_idToken'},
      );
      debugPrint('グループ $groupCode からメンバー解除: $_uid');
    } catch (e) {
      debugPrint('メンバー解除エラー: $e');
    }
  }

  /// メンバーがいるか確認し、0人ならグループ全データを削除
  Future<void> _cleanupGroupIfEmpty(String groupCode) async {
    if (_idToken == null) return;
    try {
      // メンバー一覧を取得
      final membersUrl =
          '$_firestoreBaseUrl/groups/$groupCode/members';
      final res = await http.get(
        Uri.parse(membersUrl),
        headers: {'Authorization': 'Bearer $_idToken'},
      );
      if (res.statusCode != 200) return;
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final docs = data['documents'] as List<dynamic>? ?? [];

      // 7日以上アクセスのないメンバーは無効とみなす
      final now = DateTime.now();
      int activeMembers = 0;
      final staleIds = <String>[];
      for (final doc in docs) {
        try {
          final fields = doc['fields'] as Map<String, dynamic>;
          final lastSeenStr = _firestoreStr(fields['lastSeen']);
          if (lastSeenStr != null) {
            final lastSeen = DateTime.tryParse(lastSeenStr);
            if (lastSeen != null && now.difference(lastSeen).inDays <= 7) {
              activeMembers++;
              continue;
            }
          }
          // 古いメンバーのドキュメントパスを抽出
          final docName = doc['name'] as String?;
          if (docName != null) staleIds.add(docName);
        } catch (_) {}
      }

      // 古いメンバーを削除
      for (final docPath in staleIds) {
        try {
          final deleteUrl =
              'https://firestore.googleapis.com/v1/$docPath';
          await http.delete(
            Uri.parse(deleteUrl),
            headers: {'Authorization': 'Bearer $_idToken'},
          );
        } catch (_) {}
      }

      debugPrint('グループ $groupCode: アクティブメンバー=$activeMembers');

      if (activeMembers > 0) return;

      // ── メンバー0人 → グループ全データ削除 ──
      debugPrint('グループ $groupCode: メンバー0人 → データ削除開始');

      // 1. pages サブコレクション削除
      await _deleteSubcollection(groupCode, 'pages');

      // 2. members サブコレクション削除（残りがあれば）
      await _deleteSubcollection(groupCode, 'members');

      // 3. Storage の添付ファイル削除
      await _deleteGroupStorage(groupCode);

      // 4. グループドキュメント自体を削除
      try {
        final groupDocUrl = '$_firestoreBaseUrl/groups/$groupCode';
        await http.delete(
          Uri.parse(groupDocUrl),
          headers: {'Authorization': 'Bearer $_idToken'},
        );
      } catch (_) {}

      debugPrint('グループ $groupCode: データ削除完了');
    } catch (e) {
      debugPrint('グループクリーンアップエラー: $e');
    }
  }

  /// Firestoreサブコレクション内の全ドキュメントを削除
  Future<void> _deleteSubcollection(String groupCode, String collection) async {
    if (_idToken == null) return;
    try {
      final url = '$_firestoreBaseUrl/groups/$groupCode/$collection';
      final res = await http.get(
        Uri.parse(url),
        headers: {'Authorization': 'Bearer $_idToken'},
      );
      if (res.statusCode != 200) return;
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final docs = data['documents'] as List<dynamic>? ?? [];
      for (final doc in docs) {
        final docName = doc['name'] as String?;
        if (docName == null) continue;
        try {
          final deleteUrl = 'https://firestore.googleapis.com/v1/$docName';
          await http.delete(
            Uri.parse(deleteUrl),
            headers: {'Authorization': 'Bearer $_idToken'},
          );
        } catch (_) {}
      }
    } catch (e) {
      debugPrint('サブコレクション $collection 削除エラー: $e');
    }
  }

  /// Firebase Storage のグループフォルダ内ファイルを削除
  Future<void> _deleteGroupStorage(String groupCode) async {
    if (_idToken == null) return;
    try {
      // Storage REST API: prefix でリストしてから各オブジェクトを削除
      final prefix = Uri.encodeComponent('groups/$groupCode/');
      final listUrl = '$_storageUploadUrl?prefix=$prefix';
      final res = await http.get(
        Uri.parse(listUrl),
        headers: {'Authorization': 'Bearer $_idToken'},
      );
      if (res.statusCode != 200) return;
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final items = data['items'] as List<dynamic>? ?? [];
      for (final item in items) {
        final name = item['name'] as String?;
        if (name == null) continue;
        try {
          final encoded = Uri.encodeComponent(name);
          final deleteUrl = '$_storageUploadUrl/$encoded';
          await http.delete(
            Uri.parse(deleteUrl),
            headers: {'Authorization': 'Bearer $_idToken'},
          );
          debugPrint('Storage削除: $name');
        } catch (_) {}
      }
    } catch (e) {
      debugPrint('Storageクリーンアップエラー: $e');
    }
  }

  /// グループのメタ情報をFirestoreに書き込む
  Future<void> _writeGroupMeta(String groupCode) async {
    if (_idToken == null) return;
    final url = '$_firestoreBaseUrl/groups/$groupCode';
    await http.patch(
      Uri.parse('$url?updateMask.fieldPaths=createdAt&updateMask.fieldPaths=host'),
      headers: {
        'Authorization': 'Bearer $_idToken',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'fields': {
          'createdAt': {'stringValue': DateTime.now().toIso8601String()},
          'host': {'stringValue': _uid ?? ''},
        },
      }),
    );
  }

  // ── Firestoreデータ読み書き ───────────────────────────────────────────────

  /// グループの全ページをFirestoreから取得してローカルに反映
  Future<void> _fetchGroupPages() async {
    if (!_firebaseEnabled || _syncGroupId == null || _idToken == null) return;
    try {
      final url = '$_firestoreBaseUrl/groups/$_syncGroupId/pages';
      final res = await http.get(
        Uri.parse(url),
        headers: {'Authorization': 'Bearer $_idToken'},
      );
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final docs = data['documents'] as List<dynamic>? ?? [];
        bool changed = false;
        for (final doc in docs) {
          try {
            final fields = doc['fields'] as Map<String, dynamic>;
            final jsonStr = _firestoreStr(fields['json']);
            if (jsonStr == null) continue;
            final pageData = jsonDecode(jsonStr) as Map<String, dynamic>;
            final page = MindMapPage.fromJson(pageData);
            // 添付ファイル・画像をStorageからダウンロード
            await _downloadPageAttachments(page);
            final idx = _pages.indexWhere((p) => p.id == page.id);
            if (idx < 0) {
              _pages.add(page);
              changed = true;
            } else if (!_firestoreSyncing) {
              _pages[idx].nodes..clear()..addAll(page.nodes);
              _pages[idx].connections..clear()..addAll(page.connections);
              changed = true;
            }
            // 付箋（namedGroups）を復元
            final ngJson = _firestoreStr(fields['namedGroupsJson']);
            if (ngJson != null && ngJson.isNotEmpty) {
              _applyNamedGroupsJson(page.id, ngJson);
              changed = true;
            }
          } catch (_) {}
        }
        if (changed) {
          await _saveToStorageLocal();
          await _saveNamedGroups(); // 付箋情報も永続化
          notifyListeners();
        }
      } else if (res.statusCode == 401) {
        await _signInAnonymously();
      }
    } catch (e) {
      debugPrint('Firestore fetch error: $e');
    }
  }

  String? _firestoreStr(dynamic val) {
    if (val == null) return null;
    if (val is Map) return val['stringValue'] as String?;
    return null;
  }

  /// ページをFirestoreのグループに保存
  Future<void> _savePageToFirestore(String pageId, {bool retried = false}) async {
    if (!_firebaseEnabled || _syncGroupId == null || _idToken == null) return;
    final idx = _pages.indexWhere((p) => p.id == pageId);
    if (idx < 0) return;
    _firestoreSyncing = true;
    try {
      // 添付ファイルをStorageにアップロード（バックグラウンド）
      _uploadPageAttachments(pageId);

      final pageJson = jsonEncode(_pages[idx].toJson());
      // 付箋（namedGroups）も同期
      final namedGroupsJson = _serializeNamedGroupsForPage(pageId);
      final url = '$_firestoreBaseUrl/groups/$_syncGroupId/pages/$pageId';
      final res = await http.patch(
        Uri.parse('$url?updateMask.fieldPaths=json&updateMask.fieldPaths=namedGroupsJson'),
        headers: {
          'Authorization': 'Bearer $_idToken',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'fields': {
            'json': {'stringValue': pageJson},
            'namedGroupsJson': {'stringValue': namedGroupsJson},
          },
        }),
      );
      if ((res.statusCode == 401 || res.statusCode == 403) && !retried) {
        await _ensureFreshToken();
        _firestoreSyncing = false;
        return _savePageToFirestore(pageId, retried: true);
      }
      if (res.statusCode == 200) {
        // アップロード成功: 日時を記録
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
            'page_uploaded_$pageId', DateTime.now().toUtc().toIso8601String());
      }
    } catch (e) {
      debugPrint('Firestore save error: $e');
    } finally {
      _firestoreSyncing = false;
    }
  }

  /// ページをFirestoreのグループから削除
  Future<void> _deletePageFromFirestore(String pageId) async {
    if (!_firebaseEnabled || _syncGroupId == null || _idToken == null) return;
    try {
      final url = '$_firestoreBaseUrl/groups/$_syncGroupId/pages/$pageId';
      await http.delete(
        Uri.parse(url),
        headers: {'Authorization': 'Bearer $_idToken'},
      );
    } catch (e) {
      debugPrint('Firestore delete error: $e');
    }
  }

  // ── Firebase Storage: 添付ファイル・画像の同期 ─────────────────────────────

  /// ファイルをFirebase Storageにアップロード（dart:io HttpClientでストリーミング送信）
  Future<String?> uploadAttachmentToStorage(String localPath, String fileName,
      {void Function(double progress)? onProgress}) async {
    if (!_firebaseEnabled || _syncGroupId == null || _idToken == null) return null;
    try {
      final file = File(localPath);
      if (!await file.exists()) {
        debugPrint('Storage upload: file not found: $localPath');
        return null;
      }
      final fileLength = await file.length();
      if (fileLength == 0) {
        debugPrint('Storage upload: file is empty: $localPath');
        return null;
      }

      final ext = fileName.split('.').last.toLowerCase();
      String ct = 'application/octet-stream';
      if (ext == 'jpg' || ext == 'jpeg') ct = 'image/jpeg';
      else if (ext == 'png') ct = 'image/png';
      else if (ext == 'pdf') ct = 'application/pdf';
      else if (ext == 'mp4') ct = 'video/mp4';
      else if (ext == 'mov') ct = 'video/quicktime';
      else if (ext == 'm4v') ct = 'video/x-m4v';

      final storagePath = 'groups/$_syncGroupId/attachments/$fileName';
      final encoded = Uri.encodeComponent(storagePath);
      final uploadUrl = '$_storageUploadUrl/$encoded?uploadType=media';

      debugPrint('Storage upload start: $fileName (${(fileLength / 1024 / 1024).toStringAsFixed(1)}MB)');

      // dart:io HttpClient でストリーミング送信（メモリに全体を載せない）
      final client = HttpClient();
      client.connectionTimeout = const Duration(minutes: 10);
      try {
        final request = await client.postUrl(Uri.parse(uploadUrl));
        request.headers.set('Authorization', 'Bearer $_idToken');
        request.headers.set('Content-Type', ct);
        request.contentLength = fileLength;

        // ファイルをチャンクごとに読み込んで送信
        int bytesSent = 0;
        await for (final chunk in file.openRead()) {
          request.add(chunk);
          bytesSent += chunk.length;
          final progress = (bytesSent / fileLength).clamp(0.0, 0.95);
          onProgress?.call(progress);
        }

        // レスポンス受信
        onProgress?.call(0.95);
        final response = await request.close();
        final responseBody = await response.transform(
          const Utf8Decoder(allowMalformed: true),
        ).join();

        onProgress?.call(1.0);

        if (response.statusCode == 200) {
          debugPrint('Storage upload OK: $fileName');
          // レスポンスからdownloadTokensを取得（公開URLアクセス用）
          try {
            final resJson = jsonDecode(responseBody) as Map<String, dynamic>;
            final token = resJson['downloadTokens'] as String?;
            if (token != null && token.isNotEmpty) {
              return '$_storageUploadUrl/$encoded?alt=media&token=$token';
            }
          } catch (_) {}
          return '$_storageUploadUrl/$encoded?alt=media';
        } else {
          debugPrint('Storage upload failed: ${response.statusCode} $responseBody');
          return null;
        }
      } finally {
        client.close();
      }
    } catch (e) {
      debugPrint('Storage upload error: $e');
      return null;
    }
  }

  /// Firebase Storageからファイルをダウンロードしてローカルに保存
  Future<String?> downloadAttachmentFromStorage(String fileName) async {
    if (!_firebaseEnabled || _syncGroupId == null || _idToken == null) return null;
    try {
      final storagePath = 'groups/$_syncGroupId/attachments/$fileName';
      final encoded = Uri.encodeComponent(storagePath);
      final downloadUrl = '$_storageUploadUrl/$encoded?alt=media';

      final res = await http.get(
        Uri.parse(downloadUrl),
        headers: {'Authorization': 'Bearer $_idToken'},
      );
      if (res.statusCode == 200) {
        final appDir = await getApplicationDocumentsDirectory();
        final attachDir = Directory('${appDir.path}/attachments');
        if (!await attachDir.exists()) {
          await attachDir.create(recursive: true);
        }
        final localPath = '${attachDir.path}/$fileName';
        await File(localPath).writeAsBytes(res.bodyBytes);
        debugPrint('Storage download OK: $fileName → $localPath');
        return localPath;
      } else {
        debugPrint('Storage download: ${res.statusCode} ($fileName)');
        return null;
      }
    } catch (e) {
      debugPrint('Storage download error: $e');
      return null;
    }
  }

  /// ページ内の添付ファイル・ローカル動画をすべてStorageにアップロード
  /// アップロード完了後、ノードのパスをStorage URLに書き換えてFirestoreに再保存
  Future<void> _uploadPageAttachments(String pageId) async {
    if (!_firebaseEnabled || _syncGroupId == null) return;
    final idx = _pages.indexWhere((p) => p.id == pageId);
    if (idx < 0) return;

    bool anyUpdated = false;

    for (final nodeId in _pages[idx].nodes.keys.toList()) {
      final node = _pages[idx].nodes[nodeId];
      if (node == null) continue;

      // 画像/PDF添付（Storage URL未設定かつローカルパスの場合のみ）
      if ((node.attachmentPath ?? '').isNotEmpty &&
          !node.attachmentPath!.startsWith('http') &&
          (node.attachmentStorageUrl ?? '').isEmpty) {
        final name = node.attachmentName ??
            node.attachmentPath!.split('/').last.split('\\').last;
        _uploading[nodeId] = true;
        _uploadProgress[nodeId] = 0.0;
        notifyListeners();

        final storageUrl = await uploadAttachmentToStorage(
          node.attachmentPath!, name,
          onProgress: (p) {
            _uploadProgress[nodeId] = p;
            notifyListeners();
          },
        );

        _uploading.remove(nodeId);
        _uploadProgress.remove(nodeId);

        if (storageUrl != null) {
          // ノードにStorage URLを記録（attachmentPathはローカルのまま残す）
          // storageUrlフィールドを使ってリモートURLを保持
          node.attachmentStorageUrl = storageUrl;
          anyUpdated = true;
        } else {
          lastUploadError = 'ファイルのアップロードに失敗しました: $name';
        }
        notifyListeners();
      }

      // ローカル動画ファイル（Storage URL未設定かつローカルパスの場合のみ）
      if ((node.youtubeUrl ?? '').isNotEmpty &&
          !node.youtubeUrl!.startsWith('http') &&
          !node.youtubeUrl!.startsWith('https') &&
          (node.videoStorageUrl ?? '').isEmpty) {
        final name = node.youtubeUrl!.split('/').last.split('\\').last;
        _uploading[nodeId] = true;
        _uploadProgress[nodeId] = 0.0;
        notifyListeners();

        final storageUrl = await uploadAttachmentToStorage(
          node.youtubeUrl!, name,
          onProgress: (p) {
            _uploadProgress[nodeId] = p;
            notifyListeners();
          },
        );

        _uploading.remove(nodeId);
        _uploadProgress.remove(nodeId);

        if (storageUrl != null) {
          // Storage URLを記録
          node.videoStorageUrl = storageUrl;
          anyUpdated = true;
        } else {
          lastUploadError = '動画のアップロードに失敗しました: $name';
        }
        notifyListeners();
      }
    }

    // URLが更新されたらFirestoreに再保存（ループ防止のため直接PATCH）
    if (anyUpdated) {
      await _saveToStorageLocal();
      await _resyncPageToFirestore(pageId);
    }
  }

  /// ページの namedGroups 全データを JSON 文字列にシリアライズ
  String _serializeNamedGroupsForPage(String pageId) {
    final groups = _namedGroups[pageId] ?? {};
    final colors = _groupColors[pageId] ?? {};
    final fontSizes = _groupFontSizes[pageId] ?? {};
    final fontFamilies = _groupFontFamilies[pageId] ?? {};
    return jsonEncode({
      'groups': groups.map((k, v) => MapEntry(k, v.toList())),
      'colors': colors,
      'fontSizes': fontSizes.map((k, v) => MapEntry(k, v)),
      'fontFamilies': fontFamilies,
    });
  }

  /// シリアライズされた namedGroups JSON をページに適用
  void _applyNamedGroupsJson(String pageId, String jsonStr) {
    try {
      final data = jsonDecode(jsonStr) as Map<String, dynamic>;
      // groups
      final gRaw = data['groups'] as Map<String, dynamic>? ?? {};
      final groups = <String, Set<String>>{};
      for (final e in gRaw.entries) {
        groups[e.key] = Set<String>.from(e.value as List);
      }
      _namedGroups[pageId] = groups;
      // colors
      final cRaw = data['colors'] as Map<String, dynamic>? ?? {};
      _groupColors[pageId] = cRaw.map((k, v) => MapEntry(k, (v as num).toInt()));
      // fontSizes
      final fsRaw = data['fontSizes'] as Map<String, dynamic>? ?? {};
      _groupFontSizes[pageId] = fsRaw.map((k, v) => MapEntry(k, (v as num).toDouble()));
      // fontFamilies
      final ffRaw = data['fontFamilies'] as Map<String, dynamic>? ?? {};
      _groupFontFamilies[pageId] = ffRaw.map((k, v) => MapEntry(k, v as String));
    } catch (e) {
      debugPrint('namedGroups デシリアライズエラー: $e');
    }
  }

  /// Firestoreにページを直接再保存（_uploadPageAttachmentsからのループ防止用）
  Future<void> _resyncPageToFirestore(String pageId) async {
    if (!_firebaseEnabled || _syncGroupId == null || _idToken == null) return;
    final idx = _pages.indexWhere((p) => p.id == pageId);
    if (idx < 0) return;
    try {
      final pageJson = jsonEncode(_pages[idx].toJson());
      final url = '$_firestoreBaseUrl/groups/$_syncGroupId/pages/$pageId';
      await http.patch(
        Uri.parse('$url?updateMask.fieldPaths=json'),
        headers: {
          'Authorization': 'Bearer $_idToken',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'fields': {'json': {'stringValue': pageJson}},
        }),
      );
      debugPrint('Resync to Firestore OK (after upload): $pageId');
    } catch (e) {
      debugPrint('Resync to Firestore error: $e');
    }
  }

  /// リモートからフェッチしたページの添付ファイルをローカルにダウンロード
  Future<void> _downloadPageAttachments(MindMapPage page) async {
    if (!_firebaseEnabled || _syncGroupId == null) return;
    for (final node in page.nodes.values) {
      // 画像/PDF添付: Storage URLがあればそれを使ってダウンロード
      if ((node.attachmentStorageUrl ?? '').isNotEmpty) {
        final name = node.attachmentName ??
            Uri.decodeComponent(node.attachmentStorageUrl!.split('/').last.split('?').first);
        // ローカルにファイルがなければダウンロード
        bool needDownload = true;
        if ((node.attachmentPath ?? '').isNotEmpty) {
          final localFile = File(node.attachmentPath!);
          if (localFile.existsSync()) needDownload = false;
        }
        if (needDownload) {
          final downloaded = await downloadAttachmentFromStorage(name);
          if (downloaded != null) {
            node.attachmentPath = downloaded;
          }
        }
      } else if ((node.attachmentPath ?? '').isNotEmpty &&
          (node.attachmentName ?? '').isNotEmpty) {
        // レガシー: Storage URLなしだが名前がある場合
        final localFile = File(node.attachmentPath!);
        if (!localFile.existsSync()) {
          final downloaded =
              await downloadAttachmentFromStorage(node.attachmentName!);
          if (downloaded != null) {
            node.attachmentPath = downloaded;
          }
        }
      }

      // 動画: Storage URLがあればそれを使ってダウンロード
      if ((node.videoStorageUrl ?? '').isNotEmpty) {
        final name = Uri.decodeComponent(
            node.videoStorageUrl!.split('/attachments%2F').last.split('?').first);
        bool needDownload = true;
        if ((node.youtubeUrl ?? '').isNotEmpty &&
            !node.youtubeUrl!.startsWith('http')) {
          final localFile = File(node.youtubeUrl!);
          if (localFile.existsSync()) needDownload = false;
        }
        if (needDownload) {
          _uploading[node.id] = true;
          _uploadProgress[node.id] = 0.0;
          notifyListeners();

          final downloaded = await _downloadAttachmentWithProgress(
            name, node.id,
          );

          _uploading.remove(node.id);
          _uploadProgress.remove(node.id);

          if (downloaded != null) {
            node.youtubeUrl = downloaded;
          }
          notifyListeners();
        }
      } else if ((node.youtubeUrl ?? '').isNotEmpty &&
          !node.youtubeUrl!.startsWith('http') &&
          !node.youtubeUrl!.startsWith('https')) {
        // レガシー: ローカルパスだがファイルがない場合
        final localFile = File(node.youtubeUrl!);
        if (!localFile.existsSync()) {
          final name = node.youtubeUrl!.split('/').last.split('\\').last;
          final downloaded = await downloadAttachmentFromStorage(name);
          if (downloaded != null) {
            node.youtubeUrl = downloaded;
          }
        }
      }
    }
  }

  /// 進捗付きダウンロード
  Future<String?> _downloadAttachmentWithProgress(
      String fileName, String nodeId) async {
    if (!_firebaseEnabled || _syncGroupId == null || _idToken == null) return null;
    try {
      final storagePath = 'groups/$_syncGroupId/attachments/$fileName';
      final encoded = Uri.encodeComponent(storagePath);
      final downloadUrl = '$_storageUploadUrl/$encoded?alt=media';

      final request = http.Request('GET', Uri.parse(downloadUrl));
      request.headers['Authorization'] = 'Bearer $_idToken';
      final streamedRes = await request.send();

      if (streamedRes.statusCode == 200) {
        final contentLength = streamedRes.contentLength ?? 0;
        final appDir = await getApplicationDocumentsDirectory();
        final attachDir = Directory('${appDir.path}/attachments');
        if (!await attachDir.exists()) {
          await attachDir.create(recursive: true);
        }
        final localPath = '${attachDir.path}/$fileName';
        final sink = File(localPath).openWrite();
        int received = 0;

        await for (final chunk in streamedRes.stream) {
          sink.add(chunk);
          received += chunk.length;
          if (contentLength > 0) {
            _uploadProgress[nodeId] = (received / contentLength).clamp(0.0, 1.0);
            notifyListeners();
          }
        }
        await sink.close();

        debugPrint('Storage download OK: $fileName → $localPath');
        return localPath;
      } else {
        debugPrint('Storage download: ${streamedRes.statusCode} ($fileName)');
        return null;
      }
    } catch (e) {
      debugPrint('Storage download error: $e');
      return null;
    }
  }

  /// 手動: 選択したページをクラウドにアップロード
  bool _isUploading = false;
  bool get isUploading => _isUploading;
  double _syncProgress = 0.0;
  double get syncProgress => _syncProgress;
  String _syncStatusText = '';
  String get syncStatusText => _syncStatusText;

  Future<void> uploadToCloud(List<String> pageIds) async {
    if (!_firebaseEnabled || _syncGroupId == null) {
      throw Exception('同期グループに参加してください');
    }
    await _ensureFreshToken();
    // メンバーのハートビートを更新
    await _registerMember(_syncGroupId!);
    _isUploading = true;
    _syncProgress = 0.0;
    notifyListeners();
    try {
      for (int i = 0; i < pageIds.length; i++) {
        final pageId = pageIds[i];
        final idx = _pages.indexWhere((p) => p.id == pageId);
        if (idx < 0) continue;
        _syncStatusText = '${_pages[idx].name} をアップロード中... (${i + 1}/${pageIds.length})';
        _syncProgress = i / pageIds.length;
        notifyListeners();
        await _savePageToFirestore(pageId);
      }
      _syncProgress = 1.0;
      _syncStatusText = '';
      notifyListeners();
    } finally {
      _isUploading = false;
      _syncProgress = 0.0;
      _syncStatusText = '';
      notifyListeners();
    }
  }

  /// 手動: 現在のページをクラウドにアップロード
  Future<void> syncCurrentPageToCloud() async {
    if (!_firebaseEnabled || _syncGroupId == null) {
      throw Exception('同期グループに参加してください');
    }
    await _ensureFreshToken();
    await _savePageToFirestore(currentPage.id);
  }

  /// Ctrl+R: クラウドと比較して新しければ現在ページをダウンロード
  /// 戻り値: 'downloaded' | 'up_to_date' | 'not_synced' | 'error:...'
  Future<String> autoSyncCurrentPage() async {
    if (!isSyncEnabled) return 'not_synced';
    try {
      if (!_firebaseEnabled || _idToken == null) {
        try { await _initFirebase(); } catch (_) {}
      }
      await _ensureFreshToken();
      final pageId = currentPage.id;
      final url = '$_firestoreBaseUrl/groups/$_syncGroupId/pages/$pageId';
      final res = await http.get(
        Uri.parse(url),
        headers: {'Authorization': 'Bearer $_idToken'},
      );
      if (res.statusCode != 200) return 'not_synced';
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      // Firestoreドキュメントの最終更新時刻 = 最後にアップロードされた時刻
      final cloudUpdateTimeStr = data['updateTime'] as String?;
      if (cloudUpdateTimeStr == null) return 'up_to_date';
      final cloudUpdateTime = DateTime.tryParse(cloudUpdateTimeStr);
      if (cloudUpdateTime == null) return 'up_to_date';
      // ローカルの最終アップロード日時
      final prefs = await SharedPreferences.getInstance();
      final localUploadedStr = prefs.getString('page_uploaded_$pageId');
      final localUploadedAt = localUploadedStr != null
          ? DateTime.tryParse(localUploadedStr) : null;
      // クラウドの方が新しい場合のみダウンロード
      if (localUploadedAt == null || cloudUpdateTime.isAfter(localUploadedAt)) {
        // undo履歴に積む（Ctrl+Zで戻れるように）
        _undoStacks.putIfAbsent(pageId, () => []);
        _redoStacks.putIfAbsent(pageId, () => []);
        final groups = _namedGroups[pageId] ?? {};
        _undoStacks[pageId]!.add(_PageSnapshot.from(currentPage, groups));
        if (_undoStacks[pageId]!.length > _maxHistory) {
          _undoStacks[pageId]!.removeAt(0);
        }
        _redoStacks[pageId]!.clear();
        // ページデータを適用
        final fields = data['fields'] as Map<String, dynamic>? ?? {};
        final jsonStr = _firestoreStr(fields['json']);
        if (jsonStr == null) return 'up_to_date';
        final cloudPage = MindMapPage.fromJson(
            jsonDecode(jsonStr) as Map<String, dynamic>);
        final idx = _pages.indexWhere((p) => p.id == pageId);
        if (idx >= 0) {
          _pages[idx].name = cloudPage.name;
          _pages[idx].nodes..clear()..addAll(cloudPage.nodes);
          _pages[idx].connections..clear()..addAll(cloudPage.connections);
        }
        final ngJson = _firestoreStr(fields['namedGroupsJson']);
        if (ngJson != null && ngJson.isNotEmpty) {
          _applyNamedGroupsJson(pageId, ngJson);
        }
        await _saveToStorageLocal();
        await _saveNamedGroups();
        // アップロード日時をクラウドのupdateTimeに合わせる
        await prefs.setString('page_uploaded_$pageId', cloudUpdateTimeStr);
        notifyListeners();
        return 'downloaded';
      }
      return 'up_to_date';
    } catch (e) {
      return 'error:$e';
    }
  }

  /// 画面を強制再描画（互換用）
  void refresh() => notifyListeners();

  /// 手動: クラウドからページ一覧を取得（ダウンロードせずにリスト返却）
  Future<List<MindMapPage>> fetchCloudPageList({bool retried = false}) async {
    if (!_firebaseEnabled || _syncGroupId == null) {
      throw Exception('同期グループに参加してください');
    }
    await _ensureFreshToken();
    final url = '$_firestoreBaseUrl/groups/$_syncGroupId/pages';
    final res = await http.get(
      Uri.parse(url),
      headers: {'Authorization': 'Bearer $_idToken'},
    );
    if ((res.statusCode == 401 || res.statusCode == 403) && !retried) {
      // トークンをリフレッシュしてリトライ
      await _ensureFreshToken();
      return fetchCloudPageList(retried: true);
    }
    if (res.statusCode != 200) {
      if (res.statusCode == 403) {
        throw Exception('アクセス権限エラー(403)。Firebase ConsoleでFirestoreルールを確認してください。'
            'プロジェクト「$_firestoreProjectId」のルールタブで read/write を許可してください。');
      }
      throw Exception('データ取得失敗: ${res.statusCode}');
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    final docs = data['documents'] as List<dynamic>? ?? [];
    final result = <MindMapPage>[];
    _cloudPageGroupsCache.clear();
    for (final doc in docs) {
      try {
        final fields = doc['fields'] as Map<String, dynamic>;
        final jsonStr = _firestoreStr(fields['json']);
        if (jsonStr == null) continue;
        final pageData = jsonDecode(jsonStr) as Map<String, dynamic>;
        final page = MindMapPage.fromJson(pageData);
        // namedGroups を一時キャッシュ
        final ngJson = _firestoreStr(fields['namedGroupsJson']);
        if (ngJson != null && ngJson.isNotEmpty) {
          _cloudPageGroupsCache[page.id] = ngJson;
        }
        result.add(page);
      } catch (_) {}
    }
    return result;
  }

  /// 手動: 選択したクラウドページをダウンロード（ローカルに追加or上書き）
  bool _isDownloading = false;
  bool get isDownloading => _isDownloading;

  Future<void> downloadFromCloud(List<MindMapPage> cloudPages, List<String> selectedIds) async {
    if (!_firebaseEnabled || _syncGroupId == null) {
      throw Exception('同期グループに参加してください');
    }
    // メンバーのハートビートを更新
    await _registerMember(_syncGroupId!);
    _isDownloading = true;
    _syncProgress = 0.0;
    notifyListeners();
    try {
      // ── ダウンロード前に上書き対象ページをUndo履歴に積む ──
      for (final pageId in selectedIds) {
        final idx = _pages.indexWhere((p) => p.id == pageId);
        if (idx >= 0) {
          final page = _pages[idx];
          _undoStacks.putIfAbsent(pageId, () => []);
          _redoStacks.putIfAbsent(pageId, () => []);
          final groups = _namedGroups[pageId] ?? {};
          _undoStacks[pageId]!.add(_PageSnapshot.from(page, groups));
          if (_undoStacks[pageId]!.length > _maxHistory) {
            _undoStacks[pageId]!.removeAt(0);
          }
          _redoStacks[pageId]!.clear();
        }
      }
      final selected = cloudPages.where((p) => selectedIds.contains(p.id)).toList();
      for (int i = 0; i < selected.length; i++) {
        final page = selected[i];
        _syncStatusText = '${page.name} をダウンロード中... (${i + 1}/${selected.length})';
        _syncProgress = i / selected.length;
        notifyListeners();
        // 添付ファイルをダウンロード
        await _downloadPageAttachments(page);
        // ローカルに反映
        final idx = _pages.indexWhere((p) => p.id == page.id);
        if (idx < 0) {
          _pages.add(page);
        } else {
          _pages[idx].name = page.name;
          _pages[idx].nodes..clear()..addAll(page.nodes);
          _pages[idx].connections..clear()..addAll(page.connections);
        }
        // 付箋（namedGroups）をキャッシュから復元
        final cachedNg = _cloudPageGroupsCache[page.id];
        if (cachedNg != null && cachedNg.isNotEmpty) {
          _applyNamedGroupsJson(page.id, cachedNg);
        }
      }
      _syncProgress = 1.0;
      _syncStatusText = '';
      await _saveToStorageLocal();
      await _saveNamedGroups(); // 付箋情報も永続化
      notifyListeners();
    } finally {
      _isDownloading = false;
      _syncProgress = 0.0;
      _syncStatusText = '';
      notifyListeners();
    }
  }

  /// クラウド上の指定ページを削除
  Future<void> deleteCloudPages(List<String> pageIds) async {
    if (!_firebaseEnabled || _syncGroupId == null) {
      throw Exception('同期グループに参加してください');
    }
    await _ensureFreshToken();
    for (final pageId in pageIds) {
      final url = '$_firestoreBaseUrl/groups/$_syncGroupId/pages/$pageId';
      final res = await http.delete(
        Uri.parse(url),
        headers: {'Authorization': 'Bearer $_idToken'},
      );
      if (res.statusCode != 200 && res.statusCode != 204) {
        debugPrint('クラウド削除エラー (pageId=$pageId): ${res.statusCode}');
      }
    }
  }

  // ─── マップ容量計算 ───────────────────────────────────────────────────
  /// マップ（ページ）の合計データサイズをバイト単位で返す
  /// JSON + ローカル存在するファイル（添付・動画・サムネイル）の合計
  int calculatePageSizeBytes(MindMapPage page) {
    int total = 0;
    try {
      total += utf8.encode(jsonEncode(page.toJson())).length;
    } catch (_) {}
    for (final node in page.nodes.values) {
      // 添付ファイル（画像・PDF等）
      final ap = node.attachmentPath ?? '';
      if (ap.isNotEmpty && !ap.startsWith('http')) {
        try {
          final f = File(ap);
          if (f.existsSync()) total += f.lengthSync();
        } catch (_) {}
      }
      // 動画サムネイル
      final vth = node.videoThumbnailPath ?? '';
      if (vth.isNotEmpty) {
        try {
          final f = File(vth);
          if (f.existsSync()) total += f.lengthSync();
        } catch (_) {}
      }
      // ローカル動画ファイル（mp4等が youtubeUrl にローカルパスで入る場合）
      final yu = node.youtubeUrl ?? '';
      if (yu.isNotEmpty &&
          !yu.startsWith('http') &&
          !yu.startsWith('https')) {
        try {
          final f = File(yu);
          if (f.existsSync()) total += f.lengthSync();
        } catch (_) {}
      }
    }
    return total;
  }

  /// バイト数を読みやすい単位 (B / KB / MB / GB) に整形
  static String formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  /// クラウドページの合計サイズ（バイト）を取得（HEADで実ファイルサイズも合算）
  /// 重い処理なのでダウンロードダイアログで一度だけ呼ぶ想定
  Future<int> fetchCloudPageSizeBytes(MindMapPage page) async {
    int total = 0;
    try {
      total += utf8.encode(jsonEncode(page.toJson())).length;
    } catch (_) {}
    if (_idToken == null) return total;
    // 重複URLを排除
    final urls = <String>{};
    for (final node in page.nodes.values) {
      final asu = node.attachmentStorageUrl ?? '';
      if (asu.isNotEmpty) urls.add(asu);
      final vsu = node.videoStorageUrl ?? '';
      if (vsu.isNotEmpty) urls.add(vsu);
    }
    for (final u in urls) {
      try {
        final res = await http.head(
          Uri.parse(u),
          headers: {'Authorization': 'Bearer $_idToken'},
        );
        final cl = res.headers['content-length'];
        if (cl != null) {
          final n = int.tryParse(cl);
          if (n != null) total += n;
        }
      } catch (_) {}
    }
    return total;
  }

  @override
  void dispose() {
    _syncTimer?.cancel();
    super.dispose();
  }



  Future<void> _loadFromStorage() async {
    final prefs = await SharedPreferences.getInstance();
    // v3
    final jsonStr = prefs.getString(_storageKey);
    if (jsonStr != null) {
      try {
        final List<dynamic> list = jsonDecode(jsonStr) as List<dynamic>;
        for (final item in list) {
          _pages.add(MindMapPage.fromJson(item as Map<String, dynamic>));
        }
        if (_pages.isEmpty) _addDefaultPage();
        _currentPageIndex = 0;
        notifyListeners();
        return;
      } catch (_) {}
    }
    // v2 legacy
    final v2Str = prefs.getString('mindmap_pages_v2');
    if (v2Str != null) {
      try {
        final List<dynamic> list = jsonDecode(v2Str) as List<dynamic>;
        for (final item in list) {
          _pages.add(MindMapPage.fromJson(item as Map<String, dynamic>));
        }
        if (_pages.isEmpty) _addDefaultPage();
        _currentPageIndex = 0;
        await _saveToStorage();
        notifyListeners();
        return;
      } catch (_) {}
    }
    _addDefaultPage();
    await _saveToStorage();
    notifyListeners();
  }

  Future<void> _loadFontSettings() async {
    final prefs = await SharedPreferences.getInstance();
    defaultTitleFontSize = prefs.getDouble('defaultTitleFontSize') ?? 15.0;
    defaultMemoFontSize = prefs.getDouble('defaultMemoFontSize') ?? 12.0;
    _snapEnabled = prefs.getBool('snapEnabled') ?? true;
    // 旧設定からの移行
    _channelMode = prefs.getString('channelMode') ??
        ((prefs.getBool('includeShorts') ?? false) ? 'both' : 'videos');
  }

  Future<void> _loadChannelFilterSettings() async {
    final prefs = await SharedPreferences.getInstance();
    _autoDeleteWatched = prefs.getBool('autoDeleteWatched') ?? false;
    _unwatchedLimit = prefs.getInt('unwatchedLimit') ?? 5;
    _minViewCount = prefs.getInt('minViewCount') ?? 0;
    _includeKeywords = prefs.getString('chFilterInclude') ?? '';
    _excludeKeywords = prefs.getString('chFilterExclude') ?? '';
  }

  Future<void> _saveToStorage() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _storageKey, jsonEncode(_pages.map((p) => p.toJson()).toList()));
    await prefs.setDouble('defaultTitleFontSize', defaultTitleFontSize);
    await prefs.setDouble('defaultMemoFontSize', defaultMemoFontSize);
    // 自動同期が有効なページがあればデバウンス付きで同期
    _triggerAutoSync();
  }

  /// Firestoreからの受信時に使用（ループ防止のためFirestore書き込みをしない）
  Future<void> _saveToStorageLocal() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _storageKey, jsonEncode(_pages.map((p) => p.toJson()).toList()));
  }

  void _addDefaultPage({String? name}) {
    final pageNum = _pages.length + 1;
    final page = MindMapPage(id: _uuid.v4(), name: name ?? 'マップ $pageNum');
    final root = MindMapNode(
      id: _uuid.v4(),
      title: 'メインテーマ',
      position: const Offset(900, 900),
      color: const Color(0xFF6C63FF),
    );
    page.nodes[root.id] = root;
    _pages.add(page);
  }

  void addPage({String? name}) {
    _addDefaultPage(name: name);
    _currentPageIndex = _pages.length - 1;
    _selectedNodeId = null;
    _saveToStorage();
    notifyListeners();
  }

  void switchPage(int index) {
    if (index < 0 || index >= _pages.length) return;
    _currentPageIndex = index;
    _selectedNodeId = null;
    notifyListeners();
  }

  void renamePage(int index, String name) {
    if (index < 0 || index >= _pages.length) return;
    _pages[index].name = name;
    _saveToStorage();
    notifyListeners();
  }

  void deletePage(int index) {
    if (_pages.length <= 1) return;
    final deletedId = _pages[index].id;
    _pages.removeAt(index);
    _currentPageIndex = _currentPageIndex.clamp(0, _pages.length - 1);
    _selectedNodeId = null;
    _deletePageFromFirestore(deletedId);
    _saveToStorage();
    notifyListeners();
  }

  /// ページ並び替え（Drawerからのドラッグ＆ドロップ）
  void reorderPages(int oldIndex, int newIndex) {
    if (oldIndex < 0 || oldIndex >= _pages.length) return;
    if (newIndex > _pages.length) newIndex = _pages.length;
    if (newIndex > oldIndex) newIndex -= 1;
    if (newIndex == oldIndex) return;
    final currentId = _pages.isNotEmpty
        ? _pages[_currentPageIndex].id
        : null;
    final page = _pages.removeAt(oldIndex);
    _pages.insert(newIndex, page);
    if (currentId != null) {
      final newCurrent = _pages.indexWhere((p) => p.id == currentId);
      if (newCurrent >= 0) _currentPageIndex = newCurrent;
    }
    _saveToStorage();
    notifyListeners();
  }

  void selectNode(String? id) {
    _selectedNodeId = id;
    notifyListeners();
  }

  /// FABから呼ばれる：指定位置に単独ノードを追加
  void addNodeAtCenter(Offset position) {
    const nodeW = 160.0;
    const nodeH = 42.0;
    const gap = 24.0;
    const canvasW = 20000.0;
    const canvasH = 20000.0;
    final nodeMap = currentPage.nodes;

    Offset candidate = Offset(
      position.dx.clamp(gap, canvasW - nodeW - gap),
      position.dy.clamp(gap, canvasH - nodeH - gap),
    );
    for (int i = 0; i < 30; i++) {
      bool overlap = false;
      for (final n in nodeMap.values) {
        if (_nodesOverlap(candidate, nodeW, nodeH, n, gap)) {
          overlap = true;
          candidate = Offset(candidate.dx,
              (n.position.dy + n.visualHeight + gap).clamp(gap, canvasH - nodeH - gap));
          break;
        }
      }
      if (!overlap) break;
    }
    final newNode = MindMapNode(
      id: _uuid.v4(),
      title: '',
      position: candidate,
      color: _childColor(),
    );
    _pushUndo();
    nodeMap[newNode.id] = newNode;
    _selectedNodeId = newNode.id;
    _saveToStorage();
    notifyListeners();
  }

  /// 2つのノード矩形が重なっているか判定（gap分の余白含む）
  bool _nodesOverlap(Offset pos, double w, double h, MindMapNode other, double gap) {
    final l1 = pos.dx - gap;
    final r1 = pos.dx + w + gap;
    final t1 = pos.dy - gap;
    final b1 = pos.dy + h + gap;
    final l2 = other.position.dx;
    final r2 = other.position.dx + other.width;
    final t2 = other.position.dy;
    final b2 = other.position.dy + other.visualHeight;
    return !(r1 <= l2 || r2 <= l1 || b1 <= t2 || b2 <= t1);
  }

  // ─── 自動整列 ─────────────────────────────────────────────────────────────

  /// 全ノードをツリー構造に基づいて自動整列し、接続線を最適化する
  void autoLayoutTree() {
    final nodeMap = currentPage.nodes;
    final conns = currentPage.connections;
    if (nodeMap.isEmpty) return;

    _pushUndo();

    // ── 1. ツリー構造を解析 ──
    final toIds = conns.map((c) => c.toId).toSet();
    final rootIds = nodeMap.keys.where((id) => !toIds.contains(id)).toList();
    if (rootIds.isEmpty) rootIds.addAll(nodeMap.keys);

    final childrenOf = <String, List<String>>{};
    for (final c in conns) {
      childrenOf.putIfAbsent(c.fromId, () => []);
      if (!childrenOf[c.fromId]!.contains(c.toId)) {
        childrenOf[c.fromId]!.add(c.toId);
      }
    }

    // ── 2. 各ノードのサブツリー高さを計算 ──
    const double vGap = 24.0;
    const double hGap = 60.0; // 横の間隔を狭めて直線的に
    final subtreeH = <String, double>{};
    final visited = <String>{};

    double calcH(String id) {
      if (subtreeH.containsKey(id)) return subtreeH[id]!;
      if (visited.contains(id)) { subtreeH[id] = 42.0; return 42.0; }
      visited.add(id);
      final node = nodeMap[id];
      if (node == null) { subtreeH[id] = 42.0; return 42.0; }
      final kids = childrenOf[id] ?? [];
      if (kids.isEmpty) {
        subtreeH[id] = node.visualHeight;
        return node.visualHeight;
      }
      double total = 0;
      for (final kid in kids) {
        total += calcH(kid);
      }
      total += vGap * (kids.length - 1);
      final h = total > node.visualHeight ? total : node.visualHeight;
      subtreeH[id] = h;
      return h;
    }

    // ── 3. ノードを配置 ──
    void layoutNode(String id, double x, double y, double slotH) {
      final node = nodeMap[id];
      if (node == null) return;
      final nodeY = y + (slotH - node.visualHeight) / 2;
      nodeMap[id] = node.copyWith(
        position: Offset(x.clamp(0.0, 20000.0), nodeY.clamp(0.0, 20000.0)),
        // 整列時にanchorModeをfourWayに拡張して柔軟な接続を許可
        anchorMode: NodeAnchorMode.fourWay,
      );
      final kids = childrenOf[id] ?? [];
      if (kids.isEmpty) return;
      final childX = x + node.width + hGap;
      double kidsTotalH = 0;
      for (final kid in kids) {
        kidsTotalH += calcH(kid);
      }
      kidsTotalH += vGap * (kids.length - 1);
      double childY = y + (slotH - kidsTotalH) / 2;
      for (final kid in kids) {
        final kidH = calcH(kid);
        layoutNode(kid, childX, childY, kidH);
        childY += kidH + vGap;
      }
    }

    for (final rid in rootIds) { calcH(rid); }

    const double startX = 200.0;
    double startY = 200.0;
    for (final rid in rootIds) {
      final h = subtreeH[rid] ?? 42.0;
      layoutNode(rid, startX, startY, h);
      startY += h + vGap;
    }

    // 孤立ノードを下に並べる
    final laidOut = <String>{};
    void collectLaid(String id) {
      laidOut.add(id);
      for (final kid in childrenOf[id] ?? []) { collectLaid(kid); }
    }
    for (final rid in rootIds) { collectLaid(rid); }
    double orphanY = startY + 40;
    for (final node in nodeMap.values.toList()) {
      if (!laidOut.contains(node.id)) {
        nodeMap[node.id] = node.copyWith(
          position: Offset(startX, orphanY.clamp(0.0, 20000.0)),
        );
        orphanY += node.visualHeight + vGap;
      }
    }

    // ── 4. 接続のアンカー方向を最適化（直線に近くする） ──
    _optimizeConnectionAnchors();

    _saveToStorage();
    notifyListeners();
  }

  /// 全接続のアンカー方向を、ノード位置に基づいて最適な直線に最も近い方向に再設定する
  void _optimizeConnectionAnchors() {
    final nodeMap = currentPage.nodes;
    final conns = currentPage.connections;
    final newConns = <NodeConnection>[];

    for (final conn in conns) {
      final from = nodeMap[conn.fromId];
      final to = nodeMap[conn.toId];
      if (from == null || to == null) {
        newConns.add(conn);
        continue;
      }
      final fc = from.center;
      final tc = to.center;
      final dx = tc.dx - fc.dx;
      final dy = tc.dy - fc.dy;

      AnchorDirection fromDir;
      AnchorDirection toDir;

      if (dx.abs() > dy.abs() * 1.5) {
        // 横方向が圧倒的 → east/west で水平直線
        if (dx > 0) {
          fromDir = AnchorDirection.east;
          toDir = AnchorDirection.west;
        } else {
          fromDir = AnchorDirection.west;
          toDir = AnchorDirection.east;
        }
      } else if (dy.abs() > dx.abs() * 1.5) {
        // 縦方向が圧倒的 → north/south で垂直直線
        if (dy > 0) {
          fromDir = AnchorDirection.south;
          toDir = AnchorDirection.north;
        } else {
          fromDir = AnchorDirection.north;
          toDir = AnchorDirection.south;
        }
      } else {
        // 斜め → 横主体で接続（ツリーは横に広がるため）
        if (dx > 0) {
          fromDir = AnchorDirection.east;
          toDir = AnchorDirection.west;
        } else {
          fromDir = AnchorDirection.west;
          toDir = AnchorDirection.east;
        }
      }

      newConns.add(NodeConnection(
        fromId: conn.fromId,
        fromAnchor: fromDir,
        toId: conn.toId,
        toAnchor: toDir,
      ));
    }

    conns
      ..clear()
      ..addAll(newConns);
  }

  /// 指定ノードの位置を確定し、重なる周囲ノードを上下に押しのける
  void pushSurroundingNodes(String placedNodeId) {
    final nodeMap = currentPage.nodes;
    final placed = nodeMap[placedNodeId];
    if (placed == null) return;

    const double pad = 16.0;
    final movedIds = <String>{placedNodeId}; // 移動済みID（再処理防止）
    // 処理キュー: 押しのけ元のノードIDリスト
    final queue = <String>[placedNodeId];

    int iterations = 0;
    while (queue.isNotEmpty && iterations < 200) {
      iterations++;
      final srcId = queue.removeAt(0);
      final src = nodeMap[srcId];
      if (src == null) continue;

      final srcTop = src.position.dy;
      final srcBottom = src.position.dy + src.visualHeight;
      final srcCenterY = srcTop + src.visualHeight / 2;
      final srcLeft = src.position.dx;
      final srcRight = src.position.dx + src.width;

      for (final other in nodeMap.values.toList()) {
        if (movedIds.contains(other.id)) continue;
        // X方向で重なっていなければスキップ
        final otherRight = other.position.dx + other.width;
        if (srcLeft >= otherRight + pad || srcRight + pad <= other.position.dx) continue;
        // Y方向で重なっていなければスキップ
        final otherBottom = other.position.dy + other.visualHeight;
        if (srcTop >= otherBottom + pad || srcBottom + pad <= other.position.dy) continue;

        // 重なっている → 押す方向を決定
        final otherCenterY = other.position.dy + other.visualHeight / 2;
        double newY;
        if (otherCenterY >= srcCenterY) {
          // 相手が下寄り → 下に押す
          newY = srcBottom + pad;
        } else {
          // 相手が上寄り → 上に押す
          newY = srcTop - other.visualHeight - pad;
          if (newY < 0) newY = 0;
        }
        final delta = newY - other.position.dy;
        if (delta.abs() < 0.5) continue;

        // 押されるノードのすべての子孫も一緒に移動
        final subtreeIds = _collectDescendants(other.id);
        subtreeIds.add(other.id);
        for (final sid in subtreeIds) {
          final sn = nodeMap[sid];
          if (sn == null) continue;
          nodeMap[sid] = sn.copyWith(
            position: Offset(
              sn.position.dx,
              (sn.position.dy + delta).clamp(0.0, 20000.0),
            ),
          );
          movedIds.add(sid);
        }
        // 押されたノードとその子孫もキューに追加してカスケード
        for (final sid in subtreeIds) {
          queue.add(sid);
        }
      }
    }
    _saveToStorage();
    notifyListeners();
  }

  /// ノードの子孫（接続先を再帰的にたどる）IDを収集
  Set<String> _collectDescendants(String nodeId) {
    final result = <String>{};
    final stack = <String>[nodeId];
    while (stack.isNotEmpty) {
      final id = stack.removeLast();
      for (final conn in currentPage.connections) {
        if (conn.fromId == id && !result.contains(conn.toId)) {
          result.add(conn.toId);
          stack.add(conn.toId);
        }
      }
    }
    return result;
  }

  /// 2ノードを接続。最も近いアンカーペアを自動選択。
  void connectNodes(String fromId, String toId,
      AnchorDirection fromAnchor, AnchorDirection toAnchor) {
    if (fromId == toId) return;
    final nodeMap = currentPage.nodes;
    if (!nodeMap.containsKey(fromId) || !nodeMap.containsKey(toId)) return;

    // 既に同じ接続があれば何もしない
    final conns = currentPage.connections;
    final exists = conns.any((c) =>
        (c.fromId == fromId && c.toId == toId) ||
        (c.fromId == toId && c.toId == fromId));
    if (exists) return;

    _pushUndo();
    conns.add(NodeConnection(
      fromId: fromId,
      fromAnchor: fromAnchor,
      toId: toId,
      toAnchor: toAnchor,
    ));
    _saveToStorage();
    notifyListeners();
  }

  /// 2ノード間の接続を解除
  void disconnectNodes(String id1, String id2) {
    _pushUndo();
    currentPage.connections.removeWhere((c) =>
        (c.fromId == id1 && c.toId == id2) ||
        (c.fromId == id2 && c.toId == id1));
    _saveToStorage();
    notifyListeners();
  }

  /// 接続のプロパティを更新（太さ・矢印表示・矢印先端サイズ）
  void updateConnection(String fromId, String toId,
      {double? strokeWidth, bool? showArrow, double? arrowHeadScale}) {
    final conns = currentPage.connections;
    final idx = conns.indexWhere((c) => c.fromId == fromId && c.toId == toId);
    if (idx == -1) return;
    _pushUndo();
    conns[idx] = conns[idx].copyWith(
      strokeWidth: strokeWidth,
      showArrow: showArrow,
      arrowHeadScale: arrowHeadScale,
    );
    _saveToStorage();
    notifyListeners();
  }

  /// 複数の接続を一括更新（同じ値を全てに適用、Undoは1回分にまとめる）
  void updateConnections(
    List<NodeConnection> targets, {
    double? strokeWidth,
    bool? showArrow,
    double? arrowHeadScale,
  }) {
    if (targets.isEmpty) return;
    final conns = currentPage.connections;
    bool changed = false;
    _pushUndo();
    for (final t in targets) {
      final idx = conns.indexWhere(
          (c) => c.fromId == t.fromId && c.toId == t.toId);
      if (idx == -1) continue;
      conns[idx] = conns[idx].copyWith(
        strokeWidth: strokeWidth,
        showArrow: showArrow,
        arrowHeadScale: arrowHeadScale,
      );
      changed = true;
    }
    if (changed) {
      _saveToStorage();
      notifyListeners();
    }
  }

  /// 接続の方向を反転（A→B を B→A に）
  void reverseConnection(String fromId, String toId) {
    final conns = currentPage.connections;
    final idx = conns.indexWhere((c) => c.fromId == fromId && c.toId == toId);
    if (idx == -1) return;
    _pushUndo();
    final old = conns[idx];
    conns[idx] = NodeConnection(
      fromId: old.toId,
      fromAnchor: old.toAnchor,
      toId: old.fromId,
      toAnchor: old.fromAnchor,
      strokeWidth: old.strokeWidth,
      showArrow: old.showArrow,
      arrowHeadScale: old.arrowHeadScale,
    );
    _saveToStorage();
    notifyListeners();
  }

  // ── 名前付きグループ ──────────────────────────────────────────────────
  /// ページID → { グループ名 → ノードIDリスト }
  final Map<String, Map<String, Set<String>>> _namedGroups = {};
  /// ページID → { グループ名 → カラーインデックス }
  final Map<String, Map<String, int>> _groupColors = {};
  /// ページID → { グループ名 → フォントサイズ }
  final Map<String, Map<String, double>> _groupFontSizes = {};
  /// ページID → { グループ名 → フォントファミリー }
  final Map<String, Map<String, String>> _groupFontFamilies = {};
  /// ページID → { グループ名 → 整列行数 }
  final Map<String, Map<String, int>> _groupLayoutRows = {};
  /// ページID → { グループ名 → 整列モード } 'row'=行数指定 / 'col'=列数指定
  final Map<String, Map<String, String>> _groupLayoutModes = {};
  /// ページID → { グループ名 → 枠の追加パディング [left, top, right, bottom] }
  final Map<String, Map<String, List<double>>> _groupPadding = {};

  /// 現在のページの名前付きグループ一覧
  Map<String, Set<String>> get namedGroups =>
      _namedGroups[_pageId] ?? {};

  /// グループのカラーインデックスを取得（-1なら自動）
  int getGroupColorIndex(String name) =>
      _groupColors[_pageId]?[name] ?? -1;

  /// グループのカラーインデックスを設定
  void setGroupColor(String name, int colorIndex) {
    final id = _pageId;
    _groupColors.putIfAbsent(id, () => {});
    _groupColors[id]![name] = colorIndex;
    _saveNamedGroups();
    notifyListeners();
  }

  /// グループのフォントサイズを取得（null = デフォルト13）
  double getGroupFontSize(String name) =>
      _groupFontSizes[_pageId]?[name] ?? 13.0;

  void setGroupFontSize(String name, double size) {
    final id = _pageId;
    _groupFontSizes.putIfAbsent(id, () => {});
    _groupFontSizes[id]![name] = size;
    _saveNamedGroups();
    notifyListeners();
  }

  /// グループのフォントファミリーを取得（空 = デフォルト）
  String getGroupFontFamily(String name) =>
      _groupFontFamilies[_pageId]?[name] ?? '';

  void setGroupFontFamily(String name, String family) {
    final id = _pageId;
    _groupFontFamilies.putIfAbsent(id, () => {});
    _groupFontFamilies[id]![name] = family;
    _saveNamedGroups();
    notifyListeners();
  }

  /// グループの整列行数を取得（デフォルト3）
  int getGroupLayoutRows(String name) =>
      _groupLayoutRows[_pageId]?[name] ?? 3;

  void setGroupLayoutRows(String name, int rows) {
    final id = _pageId;
    _groupLayoutRows.putIfAbsent(id, () => {});
    _groupLayoutRows[id]![name] = rows.clamp(1, 20);
    _saveNamedGroups();
    notifyListeners();
  }

  /// グループの整列モード ('row'=行数指定 / 'col'=列数指定)
  String getGroupLayoutMode(String name) =>
      _groupLayoutModes[_pageId]?[name] ?? 'row';

  void setGroupLayoutMode(String name, String mode) {
    final id = _pageId;
    _groupLayoutModes.putIfAbsent(id, () => {});
    _groupLayoutModes[id]![name] = (mode == 'col') ? 'col' : 'row';
    _saveNamedGroups();
    notifyListeners();
  }

  /// グループの枠の追加パディング [left, top, right, bottom]
  List<double> getGroupPadding(String name) =>
      _groupPadding[_pageId]?[name] ?? const [0.0, 0.0, 0.0, 0.0];

  void setGroupPadding(String name, List<double> padding) {
    final id = _pageId;
    _groupPadding.putIfAbsent(id, () => {});
    // 負値を許可しない
    final p = List<double>.generate(
        4, (i) => (i < padding.length ? padding[i] : 0.0).clamp(0.0, 10000.0));
    _groupPadding[id]![name] = p;
    _saveNamedGroups();
    notifyListeners();
  }

  /// グループ内のノードをグリッド状に整列
  /// mode が 'row' なら行数固定、'col' なら列数固定
  void arrangeGroup(String groupName,
      {double gapX = 40.0, double gapY = 40.0}) {
    final ids = namedGroups[groupName];
    if (ids == null || ids.isEmpty) return;
    final nodeList = ids
        .map((id) => currentPage.nodes[id])
        .whereType<MindMapNode>()
        .toList();
    if (nodeList.isEmpty) return;
    _pushUndo();
    // 基準位置 = グループ内の最左上のノード
    double baseX = double.infinity, baseY = double.infinity;
    for (final n in nodeList) {
      if (n.position.dx < baseX) baseX = n.position.dx;
      if (n.position.dy < baseY) baseY = n.position.dy;
    }
    final target = getGroupLayoutRows(groupName);
    final mode = getGroupLayoutMode(groupName);
    final int cols;
    if (mode == 'col') {
      // 列数指定モード
      cols = target;
    } else {
      // 行数指定モード → 列数を自動算出
      cols = (nodeList.length / target).ceil();
    }
    // 列幅は最大幅、行高は最大visualHeightを基準
    double maxW = 0, maxH = 0;
    for (final n in nodeList) {
      if (n.width > maxW) maxW = n.width;
      if (n.visualHeight > maxH) maxH = n.visualHeight;
    }
    for (int i = 0; i < nodeList.length; i++) {
      final row = i ~/ cols;
      final col = i % cols;
      final pos = Offset(
        baseX + col * (maxW + gapX),
        baseY + row * (maxH + gapY),
      );
      final n = nodeList[i];
      currentPage.nodes[n.id] = n.copyWith(position: pos);
    }
    _saveToStorage();
    notifyListeners();
  }

  /// 名前付きグループを追加・更新
  void setNamedGroup(String name, Set<String> nodeIds) {
    final id = _pageId;
    _pushUndo();
    _namedGroups.putIfAbsent(id, () => {});
    _namedGroups[id]![name] = Set.of(nodeIds);
    _saveNamedGroups();
    notifyListeners();
  }

  /// 名前付きグループを削除
  void removeNamedGroup(String name) {
    final id = _pageId;
    _pushUndo();
    _namedGroups[id]?.remove(name);
    _groupColors[id]?.remove(name);
    _groupFontSizes[id]?.remove(name);
    _groupFontFamilies[id]?.remove(name);
    _groupLayoutRows[id]?.remove(name);
    _groupLayoutModes[id]?.remove(name);
    _groupPadding[id]?.remove(name);
    _saveNamedGroups();
    notifyListeners();
  }

  /// 名前付きグループの名前を変更（色・フォントサイズ・フォントファミリーを引き継ぐ）
  void renameNamedGroup(String oldName, String newName) {
    if (oldName == newName) return;
    final id = _pageId;
    final groups = _namedGroups[id];
    if (groups == null || !groups.containsKey(oldName)) return;

    // ノードIDセットを引き継ぎ
    final nodeIds = groups[oldName]!;
    groups[newName] = Set.of(nodeIds);
    groups.remove(oldName);

    // 色を引き継ぎ
    final colorIdx = _groupColors[id]?[oldName];
    if (colorIdx != null) {
      _groupColors.putIfAbsent(id, () => {});
      _groupColors[id]![newName] = colorIdx;
      _groupColors[id]!.remove(oldName);
    }

    // フォントサイズを引き継ぎ
    final fontSize = _groupFontSizes[id]?[oldName];
    if (fontSize != null) {
      _groupFontSizes.putIfAbsent(id, () => {});
      _groupFontSizes[id]![newName] = fontSize;
      _groupFontSizes[id]!.remove(oldName);
    }

    // フォントファミリーを引き継ぎ
    final family = _groupFontFamilies[id]?[oldName];
    if (family != null) {
      _groupFontFamilies.putIfAbsent(id, () => {});
      _groupFontFamilies[id]![newName] = family;
      _groupFontFamilies[id]!.remove(oldName);
    }

    // 整列行数を引き継ぎ
    final rows = _groupLayoutRows[id]?[oldName];
    if (rows != null) {
      _groupLayoutRows.putIfAbsent(id, () => {});
      _groupLayoutRows[id]![newName] = rows;
      _groupLayoutRows[id]!.remove(oldName);
    }

    // 整列モードを引き継ぎ
    final mode = _groupLayoutModes[id]?[oldName];
    if (mode != null) {
      _groupLayoutModes.putIfAbsent(id, () => {});
      _groupLayoutModes[id]![newName] = mode;
      _groupLayoutModes[id]!.remove(oldName);
    }

    // パディングを引き継ぎ
    final pad = _groupPadding[id]?[oldName];
    if (pad != null) {
      _groupPadding.putIfAbsent(id, () => {});
      _groupPadding[id]![newName] = List<double>.of(pad);
      _groupPadding[id]!.remove(oldName);
    }

    _saveNamedGroups();
    notifyListeners();
  }

  Future<void> _saveNamedGroups() async {
    final prefs = await SharedPreferences.getInstance();
    final map = <String, dynamic>{};
    for (final e in _namedGroups.entries) {
      final groups = <String, dynamic>{};
      for (final g in e.value.entries) {
        groups[g.key] = g.value.toList();
      }
      map[e.key] = groups;
    }
    await prefs.setString('namedGroups', jsonEncode(map));
    // カラー保存
    final cMap = <String, dynamic>{};
    for (final e in _groupColors.entries) { cMap[e.key] = e.value; }
    await prefs.setString('groupColors', jsonEncode(cMap));
    // フォントサイズ保存
    final fsMap = <String, dynamic>{};
    for (final e in _groupFontSizes.entries) { fsMap[e.key] = e.value; }
    await prefs.setString('groupFontSizes', jsonEncode(fsMap));
    // フォントファミリー保存
    final ffMap = <String, dynamic>{};
    for (final e in _groupFontFamilies.entries) { ffMap[e.key] = e.value; }
    await prefs.setString('groupFontFamilies', jsonEncode(ffMap));
    // 整列行数保存
    final lrMap = <String, dynamic>{};
    for (final e in _groupLayoutRows.entries) { lrMap[e.key] = e.value; }
    await prefs.setString('groupLayoutRows', jsonEncode(lrMap));
    // 整列モード保存
    final lmMap = <String, dynamic>{};
    for (final e in _groupLayoutModes.entries) { lmMap[e.key] = e.value; }
    await prefs.setString('groupLayoutModes', jsonEncode(lmMap));
    // パディング保存
    final pdMap = <String, dynamic>{};
    for (final e in _groupPadding.entries) { pdMap[e.key] = e.value; }
    await prefs.setString('groupPadding', jsonEncode(pdMap));
  }

  Future<void> _loadNamedGroups() async {
    final prefs = await SharedPreferences.getInstance();
    final str = prefs.getString('namedGroups');
    if (str == null) return;
    try {
      final map = jsonDecode(str) as Map<String, dynamic>;
      for (final e in map.entries) {
        final groups = <String, Set<String>>{};
        final gMap = e.value as Map<String, dynamic>;
        for (final g in gMap.entries) {
          groups[g.key] = Set<String>.from(g.value as List);
        }
        _namedGroups[e.key] = groups;
      }
    } catch (_) {}
    // カラー読込
    final cStr = prefs.getString('groupColors');
    if (cStr != null) {
      try {
        final cMap = jsonDecode(cStr) as Map<String, dynamic>;
        for (final e in cMap.entries) {
          _groupColors[e.key] = Map<String, int>.from(e.value as Map);
        }
      } catch (_) {}
    }
    // フォントサイズ読込
    final fsStr = prefs.getString('groupFontSizes');
    if (fsStr != null) {
      try {
        final fsMap = jsonDecode(fsStr) as Map<String, dynamic>;
        for (final e in fsMap.entries) {
          _groupFontSizes[e.key] = Map<String, double>.from(
              (e.value as Map).map((k, v) => MapEntry(k as String, (v as num).toDouble())));
        }
      } catch (_) {}
    }
    // フォントファミリー読込
    final ffStr = prefs.getString('groupFontFamilies');
    if (ffStr != null) {
      try {
        final ffMap = jsonDecode(ffStr) as Map<String, dynamic>;
        for (final e in ffMap.entries) {
          _groupFontFamilies[e.key] = Map<String, String>.from(e.value as Map);
        }
      } catch (_) {}
    }
    // 整列行数読込
    final lrStr = prefs.getString('groupLayoutRows');
    if (lrStr != null) {
      try {
        final lrMap = jsonDecode(lrStr) as Map<String, dynamic>;
        for (final e in lrMap.entries) {
          _groupLayoutRows[e.key] = Map<String, int>.from(
              (e.value as Map).map((k, v) => MapEntry(k as String, (v as num).toInt())));
        }
      } catch (_) {}
    }
    // 整列モード読込
    final lmStr = prefs.getString('groupLayoutModes');
    if (lmStr != null) {
      try {
        final lmMap = jsonDecode(lmStr) as Map<String, dynamic>;
        for (final e in lmMap.entries) {
          _groupLayoutModes[e.key] = Map<String, String>.from(e.value as Map);
        }
      } catch (_) {}
    }
    // パディング読込
    final pdStr = prefs.getString('groupPadding');
    if (pdStr != null) {
      try {
        final pdMap = jsonDecode(pdStr) as Map<String, dynamic>;
        for (final e in pdMap.entries) {
          final innerMap = <String, List<double>>{};
          for (final inner in (e.value as Map).entries) {
            innerMap[inner.key as String] = List<double>.from(
                (inner.value as List).map((x) => (x as num).toDouble()));
          }
          _groupPadding[e.key] = innerMap;
        }
      } catch (_) {}
    }
  }

  Color _childColor() {
    const colors = [
      Color(0xFF43B97F),
      Color(0xFFFF6B6B),
      Color(0xFFFFB347),
      Color(0xFF4FC3F7),
      Color(0xFFBA68C8),
    ];
    return colors[currentPage.nodes.length % colors.length];
  }

  void updateNodeTitle(String id, String title) {
    final node = currentPage.nodes[id];
    if (node == null) return;
    _pushUndo();
    currentPage.nodes[id] = node.copyWith(title: title);
    _saveToStorage();
    notifyListeners();
  }

  void updateNodePosition(String id, Offset position) {
    final node = currentPage.nodes[id];
    if (node == null) return;
    _pushUndo();
    currentPage.nodes[id] = node.copyWith(position: position);
    _saveToStorage();
    notifyListeners();
  }

  void updateNodeMemo(String id, String memo) {
    final node = currentPage.nodes[id];
    if (node == null) return;
    _pushUndo();
    currentPage.nodes[id] = node.copyWith(
      memoText: memo,
      contentType:
          memo.isNotEmpty ? NodeContentType.memo : NodeContentType.none,
    );
    _saveToStorage();
    notifyListeners();
  }

  void updateNodeYoutube(String id, String url) {
    final node = currentPage.nodes[id];
    if (node == null) return;
    _pushUndo();
    if (url.isNotEmpty) {
      currentPage.nodes[id] = node.copyWith(
        youtubeUrl: url,
        contentType: NodeContentType.youtube,
      );
    } else {
      // youtubeを消す。linkUrlが残っていればcontentTypeはそのまま
      final updated = node.copyWith(youtubeUrl: '');
      currentPage.nodes[id] = (updated.linkUrl ?? '').isNotEmpty
          ? updated
          : updated.copyWith(contentType: NodeContentType.none);
    }
    _saveToStorage();
    notifyListeners();
  }

  void updateNodeLink(String id, String url) {
    final node = currentPage.nodes[id];
    if (node == null) return;
    _pushUndo();
    if (url.isNotEmpty) {
      currentPage.nodes[id] = node.copyWith(
        linkUrl: url,
        contentType: NodeContentType.link,
      );
    } else {
      // linkを消す。youtubeUrlが残っていればcontentTypeはそのまま
      final updated = node.copyWith(linkUrl: '');
      currentPage.nodes[id] = (updated.youtubeUrl ?? '').isNotEmpty
          ? updated
          : updated.copyWith(contentType: NodeContentType.none);
    }
    _saveToStorage();
    notifyListeners();
  }

  void updateNodeColor(String id, Color color) {
    final node = currentPage.nodes[id];
    if (node == null) return;
    _pushUndo();
    currentPage.nodes[id] = node.copyWith(color: color);
    _saveToStorage();
    notifyListeners();
  }

  void updateNodeSize(String id, double width, double height) {
    final node = currentPage.nodes[id];
    if (node == null) return;
    _pushUndo();
    currentPage.nodes[id] = node.copyWith(
      width: width.clamp(80.0, 300.0),
      height: height.clamp(36.0, 200.0),
    );
    _saveToStorage();
    notifyListeners();
  }

  /// ノード個別のタイトルフォントサイズを設定（nullで全体デフォルトに戻す）
  void updateNodeTitleFontSize(String id, double? size) {
    final node = currentPage.nodes[id];
    if (node == null) return;
    _pushUndo();
    currentPage.nodes[id] = node.copyWith(
      titleFontSize: size,
    );
    _saveToStorage();
    notifyListeners();
  }

  /// ノード個別のメモフォントサイズを設定（nullで全体デフォルトに戻す）
  void updateNodeMemoFontSize(String id, double? size) {
    final node = currentPage.nodes[id];
    if (node == null) return;
    _pushUndo();
    currentPage.nodes[id] = node.copyWith(
      memoFontSize: size,
    );
    _saveToStorage();
    notifyListeners();
  }

  void setDefaultTitleFontSize(double size) {
    defaultTitleFontSize = size.clamp(8.0, 28.0);
    _saveToStorage();
    notifyListeners();
  }

  void setDefaultMemoFontSize(double size) {
    defaultMemoFontSize = size.clamp(6.0, 22.0);
    _saveToStorage();
    notifyListeners();
  }

  /// ノードのアンカーモードを切替（2→4→8→2...）
  void cycleAnchorMode(String id) {
    final node = currentPage.nodes[id];
    if (node == null) return;
    _pushUndo();
    final next = NodeAnchorMode.values[
        (node.anchorMode.index + 1) % NodeAnchorMode.values.length];
    currentPage.nodes[id] = node.copyWith(anchorMode: next);
    _saveToStorage();
    notifyListeners();
  }

  /// YouTube検索結果からノードを自動生成（生成済みは除外）
  /// [startIndex] から最大 [batchSize] 件を生成。戻り値は (parentId, 残り件数)。
  (String, int) addYoutubeNodes(String keyword, List<String> videoIds,
      List<String> titles, Offset basePos,
      {int startIndex = 0, int batchSize = 10, String? existingParentId}) {
    const gap = 16.0;
    final nodeMap = currentPage.nodes;

    // 生成済み動画を除外
    final newIds = <String>[];
    final newTitles = <String>[];
    for (int i = 0; i < videoIds.length; i++) {
      if (!_generatedVideoIds.contains(videoIds[i])) {
        newIds.add(videoIds[i]);
        newTitles.add(titles[i]);
      }
    }

    // 親ノード（キーワード）— 既存の親があればそれを使う
    String parentId;
    if (existingParentId != null && nodeMap.containsKey(existingParentId)) {
      parentId = existingParentId;
    } else {
      parentId = _uuid.v4();
      final parent = MindMapNode(
        id: parentId,
        title: keyword,
        position: basePos,
        color: const Color(0xFFE53935),
      );
      nodeMap[parentId] = parent;
    }

    // 新しい動画が0件なら親ノードだけ返す
    if (newIds.isEmpty) {
      _saveToStorage();
      notifyListeners();
      return (parentId, 0);
    }

    // 既存の子ノードの最下部Y座標を求める
    double? existingBottom;
    for (final c in currentPage.connections) {
      if (c.fromId == parentId) {
        final child = nodeMap[c.toId];
        if (child != null) {
          final bottom = child.position.dy + child.visualHeight + gap;
          if (existingBottom == null || bottom > existingBottom) {
            existingBottom = bottom;
          }
        }
      }
    }

    // startIndex から batchSize 件分を生成
    final endIndex = (startIndex + batchSize).clamp(0, newIds.length);
    final count = endIndex - startIndex;

    double currentY;
    if (existingBottom != null) {
      // 追加生成: 既存の子の下に配置
      currentY = existingBottom;
    } else {
      // 初回生成: 仮ノードで合計高さを計算し、親の中央に揃える
      double totalH = 0;
      for (int i = startIndex; i < endIndex; i++) {
        final temp = MindMapNode(
          id: _uuid.v4(),
          title: newTitles[i],
          position: Offset.zero,
          youtubeUrl: 'https://www.youtube.com/watch?v=${newIds[i]}',
          contentType: NodeContentType.youtube,
          color: _childColor(),
        );
        totalH += temp.visualHeight;
      }
      totalH += gap * (count - 1);
      final parentNode = nodeMap[parentId];
      final parentCenterY = parentNode != null
          ? parentNode.position.dy + parentNode.visualHeight / 2
          : basePos.dy;
      currentY = (parentCenterY - totalH / 2).clamp(0.0, 20000.0);
    }

    for (int i = startIndex; i < endIndex; i++) {
      final childId = _uuid.v4();
      final childPos = Offset(basePos.dx + 200, currentY);
      final child = MindMapNode(
        id: childId,
        title: newTitles[i],
        position: childPos,
        youtubeUrl: 'https://www.youtube.com/watch?v=${newIds[i]}',
        contentType: NodeContentType.youtube,
        color: _childColor(),
      );
      nodeMap[childId] = child;

      currentPage.connections.add(NodeConnection(
        fromId: parentId,
        fromAnchor: AnchorDirection.east,
        toId: childId,
        toAnchor: AnchorDirection.west,
      ));

      _generatedVideoIds.add(newIds[i]);
      currentY += child.visualHeight + gap;
    }

    _saveToStorage();
    _saveGeneratedIds();
    notifyListeners();

    final remaining = newIds.length - endIndex;
    return (parentId, remaining);
  }

  /// プレイリストからノードを生成（動画タイトルをそのまま使用、5件ずつ）
  /// プレイリストからノードを生成（5件ずつ、親ノード中央展開）
  /// 戻り値: (parentId, remaining, loadMoreNodeId?)
  /// 戻り値: (parentId, remainingUnseen, loadMoreNodeId, nextStartIndex)
  (String, int, String?, int) addPlaylistNodes(String playlistId, List<String> videoIds,
      List<String> titles, Offset basePos,
      {required String parentNodeId, int startIndex = 0, int batchSize = 5}) {
    const gap = 16.0;
    final nodeMap = currentPage.nodes;

    if (videoIds.isEmpty) return ('', 0, null, 0);

    final parentId = parentNodeId;
    final parentNode = nodeMap[parentId];

    // startIndex以降で未生成の動画だけを収集（最大batchSize件）
    final pickedIndices = <int>[];
    for (int i = startIndex; i < videoIds.length && pickedIndices.length < batchSize; i++) {
      if (!_generatedVideoIds.contains(videoIds[i])) {
        pickedIndices.add(i);
      }
    }

    if (pickedIndices.isEmpty) {
      // 未生成の動画が残っているか確認
      int remainingUnseen = 0;
      for (int i = startIndex; i < videoIds.length; i++) {
        if (!_generatedVideoIds.contains(videoIds[i])) remainingUnseen++;
      }
      return (parentId, remainingUnseen, null, startIndex);
    }

    // 実際にここまで使ったインデックス（次回のstartIndex用）
    final lastPickedIndex = pickedIndices.last;

    // 仮ノードで合計高さを計算
    final tempNodes = <MindMapNode>[];
    for (final i in pickedIndices) {
      tempNodes.add(MindMapNode(
        id: _uuid.v4(),
        title: titles[i].isNotEmpty ? titles[i] : 'Video ${i + 1}',
        position: Offset.zero,
        youtubeUrl: 'https://www.youtube.com/watch?v=${videoIds[i]}',
        contentType: NodeContentType.youtube,
        color: _childColor(),
      ));
    }
    double totalH = 0;
    for (final n in tempNodes) {
      totalH += n.visualHeight;
    }
    totalH += gap * (tempNodes.length - 1);

    // 既存の子ノードがあるか確認
    double? existingBottom;
    for (final c in currentPage.connections) {
      if (c.fromId == parentId) {
        final child = nodeMap[c.toId];
        if (child != null) {
          final bottom = child.position.dy + child.visualHeight + gap;
          if (existingBottom == null || bottom > existingBottom) {
            existingBottom = bottom;
          }
        }
      }
    }

    double startY;
    if (existingBottom != null) {
      // 既存の子がある → その下に配置
      startY = existingBottom;
    } else if (parentNode != null) {
      // 初回 → 親ノード中央に揃える
      final parentCenterY = parentNode.position.dy + parentNode.visualHeight / 2;
      startY = (parentCenterY - totalH / 2).clamp(0.0, 20000.0);
    } else {
      startY = basePos.dy;
    }

    // ノードを配置
    double currentY = startY;
    for (final temp in tempNodes) {
      final childPos = Offset(basePos.dx, currentY);
      final child = temp.copyWith(position: childPos);
      nodeMap[child.id] = child;

      currentPage.connections.add(NodeConnection(
        fromId: parentId,
        fromAnchor: AnchorDirection.east,
        toId: child.id,
        toAnchor: AnchorDirection.west,
      ));

      _generatedVideoIds.add(
          RegExp(r'v=([a-zA-Z0-9_-]{11})').firstMatch(child.youtubeUrl!)?.group(1) ?? '');
      currentY += child.visualHeight + gap;
    }

    // 残りの未生成動画数をカウント
    int remainingUnseen = 0;
    for (int i = lastPickedIndex + 1; i < videoIds.length; i++) {
      if (!_generatedVideoIds.contains(videoIds[i])) remainingUnseen++;
    }

    // 次回のstartIndexは最後にピックしたインデックスの次
    final nextStart = lastPickedIndex + 1;
    final displayed = videoIds.length - remainingUnseen;
    final total = videoIds.length;
    String? loadMoreNodeId;

    // 残りがある場合「次の5件を表示」ノードを配置
    if (remainingUnseen > 0) {
      final nextBatch = remainingUnseen.clamp(1, batchSize);
      final loadMoreId = _uuid.v4();
      final loadMoreNode = MindMapNode(
        id: loadMoreId,
        title: '▶ 次の${nextBatch}件を表示 ($displayed/$total)',
        position: Offset(basePos.dx, currentY),
        color: const Color(0xFFE53935),
        width: 180,
        height: 36,
      );
      nodeMap[loadMoreId] = loadMoreNode;
      currentPage.connections.add(NodeConnection(
        fromId: parentId,
        fromAnchor: AnchorDirection.east,
        toId: loadMoreId,
        toAnchor: AnchorDirection.west,
      ));
      loadMoreNodeId = loadMoreId;
    }

    _saveToStorage();
    _saveGeneratedIds();
    notifyListeners();

    return (parentId, remainingUnseen, loadMoreNodeId, nextStart);
  }

  Future<void> _saveGeneratedIds() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
        'generatedVideoIds', _generatedVideoIds.toList());
  }

  Future<void> _loadGeneratedIds() async {
    final prefs = await SharedPreferences.getInstance();
    final ids = prefs.getStringList('generatedVideoIds');
    if (ids != null) _generatedVideoIds.addAll(ids);
  }

  bool isVideoGenerated(String videoId) =>
      _generatedVideoIds.contains(videoId);

  int get generatedVideoCount => _generatedVideoIds.length;

  void clearGeneratedVideoIds() {
    _generatedVideoIds.clear();
    _saveGeneratedIds();
    notifyListeners();
  }

  // ─── 動画再生位置 ──────────────────────────────────────────────────────────

  void saveVideoPosition(String videoId, double seconds) {
    _videoPositions[videoId] = seconds;
    _lastWatchedVideoId = videoId;
    _saveVideoPositions();
  }

  double getVideoPosition(String videoId) =>
      _videoPositions[videoId] ?? 0;

  String? get lastWatchedVideoId => _lastWatchedVideoId;

  Future<void> _saveVideoPositions() async {
    final prefs = await SharedPreferences.getInstance();
    final map = _videoPositions.map((k, v) => MapEntry(k, v.toString()));
    await prefs.setString('videoPositions', jsonEncode(map));
    if (_lastWatchedVideoId != null) {
      await prefs.setString('lastWatchedVideoId', _lastWatchedVideoId!);
    }
  }

  Future<void> _loadVideoPositions() async {
    final prefs = await SharedPreferences.getInstance();
    final str = prefs.getString('videoPositions');
    if (str != null) {
      try {
        final map = jsonDecode(str) as Map<String, dynamic>;
        for (final e in map.entries) {
          _videoPositions[e.key] = double.tryParse(e.value.toString()) ?? 0;
        }
      } catch (_) {}
    }
    _lastWatchedVideoId = prefs.getString('lastWatchedVideoId');
  }

  // 折りたたみ時の親ノード位置を記録
  final Map<String, Offset> _collapsedPositions = {};

  void toggleNodeCollapsed(String id) {
    final node = currentPage.nodes[id];
    if (node == null) return;
    _pushUndo();

    if (node.collapsed) {
      // 展開: 親が移動していたら子孫も同じだけ移動
      final savedPos = _collapsedPositions[id];
      if (savedPos != null) {
        final delta = Offset(
          node.position.dx - savedPos.dx,
          node.position.dy - savedPos.dy,
        );
        if (delta.dx.abs() > 0.1 || delta.dy.abs() > 0.1) {
          final descendants = getDescendants(id);
          for (final descId in descendants) {
            final desc = currentPage.nodes[descId];
            if (desc != null) {
              currentPage.nodes[descId] = desc.copyWith(
                position: Offset(
                  (desc.position.dx + delta.dx).clamp(0.0, 20000.0 - desc.width),
                  (desc.position.dy + delta.dy).clamp(0.0, 20000.0 - desc.height),
                ),
              );
            }
          }
        }
        _collapsedPositions.remove(id);
      }
    } else {
      // 折りたたみ: 現在位置を記録
      _collapsedPositions[id] = node.position;
    }

    currentPage.nodes[id] = node.copyWith(collapsed: !node.collapsed);
    _saveToStorage();
    notifyListeners();
  }

  /// あるノードの子孫IDを再帰的に取得（接続の from→to 方向を子とみなす）
  Set<String> getDescendants(String nodeId) {
    final result = <String>{};
    final conns = currentPage.connections;
    void collect(String id) {
      for (final c in conns) {
        if (c.fromId == id && !result.contains(c.toId)) {
          result.add(c.toId);
          collect(c.toId);
        }
      }
    }
    collect(nodeId);
    return result;
  }

  /// 折りたたみ状態で非表示にすべきノードIDの集合
  Set<String> get hiddenNodeIds {
    final hidden = <String>{};
    for (final node in currentPage.nodes.values) {
      if (node.collapsed) {
        hidden.addAll(getDescendants(node.id));
      }
    }
    return hidden;
  }

  void deleteNode(String id) {
    final nodeMap = currentPage.nodes;
    if (!nodeMap.containsKey(id)) return;
    _pushUndo();
    nodeMap.remove(id);
    // このノードに関連するすべての接続を削除
    currentPage.connections
        .removeWhere((c) => c.fromId == id || c.toId == id);
    if (_selectedNodeId == id) _selectedNodeId = null;
    _saveToStorage();
    notifyListeners();
  }

  void clearCurrentPage() {
    _pushUndo();
    currentPage.nodes.clear();
    currentPage.connections.clear();
    _selectedNodeId = null;
    final root = MindMapNode(
      id: _uuid.v4(),
      title: 'メインテーマ',
      position: const Offset(900, 900),
      color: const Color(0xFF6C63FF),
    );
    currentPage.nodes[root.id] = root;
    _saveToStorage();
    notifyListeners();
  }

  /// 複数ノードを一括削除
  void deleteNodes(Set<String> ids) {
    final nodeMap = currentPage.nodes;
    _pushUndo();
    for (final id in ids) {
      nodeMap.remove(id);
      currentPage.connections
          .removeWhere((c) => c.fromId == id || c.toId == id);
    }
    if (ids.contains(_selectedNodeId)) _selectedNodeId = null;
    _saveToStorage();
    notifyListeners();
  }

  /// 複数ノードを一括移動（オフセット加算）
  void moveNodes(Set<String> ids, Offset delta) {
    final nodeMap = currentPage.nodes;
    _pushUndo();
    for (final id in ids) {
      final node = nodeMap[id];
      if (node == null) continue;
      nodeMap[id] = node.copyWith(
        position: Offset(
          (node.position.dx + delta.dx).clamp(0.0, 20000.0 - node.width),
          (node.position.dy + delta.dy).clamp(0.0, 20000.0 - node.height),
        ),
      );
    }
    _saveToStorage();
    notifyListeners();
  }

  /// 選択ノードを指定ページにコピー
  void copyNodesToPage(Set<String> ids, int targetPageIndex) {
    if (targetPageIndex < 0 || targetPageIndex >= _pages.length) return;
    final targetPage = _pages[targetPageIndex];
    final sourceNodes = currentPage.nodes;
    final sourceConns = currentPage.connections;

    // IDの対応マップ（旧ID → 新ID）
    final idMap = <String, String>{};
    for (final id in ids) {
      idMap[id] = _uuid.v4();
    }

    // ノードをコピー
    for (final id in ids) {
      final node = sourceNodes[id];
      if (node == null) continue;
      final newId = idMap[id]!;
      final newNode = MindMapNode(
        id: newId,
        title: node.title,
        position: node.position,
        contentType: node.contentType,
        memoText: node.memoText,
        youtubeUrl: node.youtubeUrl,
        linkUrl: node.linkUrl,
        color: node.color,
        width: node.width,
        height: node.height,
        attachmentPath: node.attachmentPath,
        attachmentName: node.attachmentName,
      );
      targetPage.nodes[newId] = newNode;
    }

    // 両端が選択範囲内の接続をコピー
    for (final conn in sourceConns) {
      if (ids.contains(conn.fromId) && ids.contains(conn.toId)) {
        targetPage.connections.add(NodeConnection(
          fromId: idMap[conn.fromId]!,
          fromAnchor: conn.fromAnchor,
          toId: idMap[conn.toId]!,
          toAnchor: conn.toAnchor,
        ));
      }
    }

    // グループ付箋のコピー（全メンバーが選択範囲に含まれる場合のみ）
    final sourceGroups = _namedGroups[currentPage.id] ?? {};
    final targetGroups = _namedGroups.putIfAbsent(targetPage.id, () => {});
    for (final entry in sourceGroups.entries) {
      final groupName = entry.key;
      final groupIds = entry.value;
      if (groupIds.isEmpty) continue;
      // 全メンバーが選択範囲に含まれるか判定
      if (!groupIds.every((id) => ids.contains(id))) continue;
      // コピー先に既に同名グループがあれば新名を作る
      var name = groupName;
      int n = 2;
      while (targetGroups.containsKey(name)) {
        name = '$groupName ($n)';
        n++;
      }
      targetGroups[name] = groupIds.map((id) => idMap[id]!).toSet();
      // 色・フォント・行数を引き継ぎ
      final colorIdx = _groupColors[currentPage.id]?[groupName];
      if (colorIdx != null) {
        _groupColors.putIfAbsent(targetPage.id, () => {})[name] = colorIdx;
      }
      final fs = _groupFontSizes[currentPage.id]?[groupName];
      if (fs != null) {
        _groupFontSizes.putIfAbsent(targetPage.id, () => {})[name] = fs;
      }
      final ff = _groupFontFamilies[currentPage.id]?[groupName];
      if (ff != null) {
        _groupFontFamilies.putIfAbsent(targetPage.id, () => {})[name] = ff;
      }
      final rows = _groupLayoutRows[currentPage.id]?[groupName];
      if (rows != null) {
        _groupLayoutRows.putIfAbsent(targetPage.id, () => {})[name] = rows;
      }
      final mode = _groupLayoutModes[currentPage.id]?[groupName];
      if (mode != null) {
        _groupLayoutModes.putIfAbsent(targetPage.id, () => {})[name] = mode;
      }
      final pad = _groupPadding[currentPage.id]?[groupName];
      if (pad != null) {
        _groupPadding.putIfAbsent(targetPage.id, () => {})[name] =
            List<double>.of(pad);
      }
    }
    _saveNamedGroups();

    _saveToStorage();
    notifyListeners();
  }

  /// 選択ノードを同じページにペースト（オフセット付きコピー）
  /// [ids] コピー対象ノードID, [connections] コピー対象接続リスト
  /// 戻り値: 新しく追加されたノードIDのセット
  Set<String> pasteNodes(Set<String> ids, List<NodeConnection> sourceConns) {
    if (ids.isEmpty) return {};
    const pasteOffset = Offset(40, 40);
    final nodeMap = currentPage.nodes;
    final idMap = <String, String>{};
    _pushUndo();
    for (final id in ids) {
      idMap[id] = _uuid.v4();
    }
    final newIds = <String>{};
    for (final id in ids) {
      final node = nodeMap[id];
      if (node == null) continue;
      final newId = idMap[id]!;
      nodeMap[newId] = MindMapNode(
        id: newId,
        title: node.title,
        position: Offset(
          (node.position.dx + pasteOffset.dx).clamp(0.0, 19000.0),
          (node.position.dy + pasteOffset.dy).clamp(0.0, 19000.0),
        ),
        contentType: node.contentType,
        memoText: node.memoText,
        youtubeUrl: node.youtubeUrl,
        linkUrl: node.linkUrl,
        color: node.color,
        width: node.width,
        height: node.height,
        anchorMode: node.anchorMode,
        attachmentPath: node.attachmentPath,
        attachmentName: node.attachmentName,
      );
      newIds.add(newId);
    }
    for (final conn in sourceConns) {
      if (ids.contains(conn.fromId) && ids.contains(conn.toId)) {
        currentPage.connections.add(NodeConnection(
          fromId: idMap[conn.fromId]!,
          fromAnchor: conn.fromAnchor,
          toId: idMap[conn.toId]!,
          toAnchor: conn.toAnchor,
        ));
      }
    }
    _saveToStorage();
    notifyListeners();
    return newIds;
  }

  /// ノードに添付ファイルを設定
  void updateNodeAttachment(String id, String path, String name) {
    final node = currentPage.nodes[id];
    if (node == null) return;
    _pushUndo();
    currentPage.nodes[id] = node.copyWith(
      attachmentPath: path,
      attachmentName: name,
      contentType: NodeContentType.attachment,
    );
    _saveToStorage();
    notifyListeners();
  }

  /// ノードの添付ファイルを削除
  void removeNodeAttachment(String id) {
    final node = currentPage.nodes[id];
    if (node == null) return;
    _pushUndo();
    currentPage.nodes[id] = node.copyWith(
      attachmentPath: '',
      attachmentName: '',
      contentType: (node.youtubeUrl ?? '').isNotEmpty
          ? NodeContentType.youtube
          : (node.linkUrl ?? '').isNotEmpty
              ? NodeContentType.link
              : (node.memoText ?? '').isNotEmpty
                  ? NodeContentType.memo
                  : NodeContentType.none,
    );
    _saveToStorage();
    notifyListeners();
  }

  /// テキストメモ付きノードを新規生成
  void addMemoNode(Offset position, String memoText) {
    const nodeW = 180.0;
    const nodeH = 42.0;
    const gap = 24.0;
    const canvasW = 20000.0;
    const canvasH = 20000.0;
    final nodeMap = currentPage.nodes;

    Offset candidate = Offset(
      position.dx.clamp(gap, canvasW - nodeW - gap),
      position.dy.clamp(gap, canvasH - nodeH - gap),
    );
    for (int i = 0; i < 30; i++) {
      bool overlap = false;
      for (final n in nodeMap.values) {
        if (_nodesOverlap(candidate, nodeW, nodeH, n, gap)) {
          overlap = true;
          candidate = Offset(candidate.dx,
              (n.position.dy + n.visualHeight + gap).clamp(gap, canvasH - nodeH - gap));
          break;
        }
      }
      if (!overlap) break;
    }
    final newNode = MindMapNode(
      id: _uuid.v4(),
      title: 'メモ',
      position: candidate,
      memoText: memoText,
      contentType: NodeContentType.memo,
      color: const Color(0xFF43B97F),
      width: nodeW,
    );
    _pushUndo();
    nodeMap[newNode.id] = newNode;
    _selectedNodeId = newNode.id;
    _saveToStorage();
    notifyListeners();
  }

  // ─── 動画サムネイル生成 ───────────────────────────────────────────────────

  /// 起動時に全ページ・全ノードのサムネイルを一括生成
  Future<void> _generateAllMissingThumbnails() async {
    for (final page in _pages) {
      for (final node in page.nodes.values.toList()) {
        final videoPath = node.youtubeUrl;
        if (videoPath == null || videoPath.isEmpty) continue;
        // YouTube URLはネットワークサムネイルを使うのでスキップ
        if (_isYoutubeUrl(videoPath)) continue;
        // 既にサムネイルがあればスキップ
        if ((node.videoThumbnailPath ?? '').isNotEmpty) {
          try {
            if (File(node.videoThumbnailPath!).existsSync()) continue;
          } catch (_) {}
        }
        // ローカルファイル or Firebase Storage URL のサムネイル生成
        await _generateThumbnailForNode(page, node);
      }
    }
  }

  static bool _isYoutubeUrl(String url) {
    return url.contains('youtube.com') || url.contains('youtu.be');
  }

  /// 1ノードの動画サムネイルを生成（ローカルファイル・Firebase Storage URL両対応）
  Future<void> _generateThumbnailForNode(MindMapPage page, MindMapNode node) async {
    if (kIsWeb) return;
    // Windows/Mac/Linuxではスキップ
    try {
      if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) return;
    } catch (_) { return; }

    final videoPath = node.youtubeUrl!;
    try {
      final appDir = await getApplicationDocumentsDirectory();
      final thumbDir = Directory('${appDir.path}/video_thumbs');
      if (!await thumbDir.exists()) await thumbDir.create(recursive: true);

      String videoSource = videoPath;
      // Firebase Storage URLの場合でもvideo_thumbnailは直接URLを扱える
      final thumbPath = await vt.VideoThumbnail.thumbnailFile(
        video: videoSource,
        thumbnailPath: thumbDir.path,
        imageFormat: vt.ImageFormat.JPEG,
        maxWidth: 320,
        quality: 50,
      );
      if (thumbPath != null && thumbPath.isNotEmpty) {
        page.nodes[node.id] = node.copyWith(videoThumbnailPath: thumbPath);
        _saveToStorage();
        notifyListeners();
      }
    } catch (e) {
      debugPrint('Auto thumbnail generation failed (${node.title}): $e');
    }
  }

  /// ローカル動画ファイルからサムネイルを生成してノードに設定
  Future<void> generateVideoThumbnail(String nodeId) async {
    final node = currentPage.nodes[nodeId];
    if (node == null) return;
    final videoPath = node.youtubeUrl;
    if (videoPath == null || videoPath.isEmpty) return;
    // YouTube URLの場合はスキップ（YouTubeはネットワークサムネイルを使う）
    if (_isYoutubeUrl(videoPath)) return;
    // 既にサムネイルがあり、かつファイルが存在する場合はスキップ
    // （URLが変わった場合は再生成するため、ファイル存在チェックのみ）
    if ((node.videoThumbnailPath ?? '').isNotEmpty) {
      try {
        final existing = File(node.videoThumbnailPath!);
        // サムネイルのファイル名にURLのハッシュが含まれているか確認
        // → video_thumbnailは毎回異なるファイル名を生成するため、
        //   ここではファイルが存在すればスキップ（同一セッション内の重複生成を防ぐ）
        if (existing.existsSync()) return;
      } catch (_) {}
    }
    // Windows/Webではスキップ（video_thumbnailはAndroid/iOSのみ）
    if (kIsWeb || Platform.isWindows || Platform.isMacOS || Platform.isLinux) return;
    try {
      final appDir = await getApplicationDocumentsDirectory();
      final thumbDir = Directory('${appDir.path}/video_thumbs');
      if (!await thumbDir.exists()) await thumbDir.create(recursive: true);
      final thumbPath = await vt.VideoThumbnail.thumbnailFile(
        video: videoPath,
        thumbnailPath: thumbDir.path,
        imageFormat: vt.ImageFormat.JPEG,
        maxWidth: 320,
        quality: 50,
        timeMs: 0,
      );
      if (thumbPath != null && thumbPath.isNotEmpty) {
        currentPage.nodes[nodeId] = node.copyWith(videoThumbnailPath: thumbPath);
        _saveToStorage();
        notifyListeners();
      }
    } catch (e) {
      debugPrint('Thumbnail generation failed: $e');
    }
  }
}
