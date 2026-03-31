import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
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

// ─── プロバイダー ─────────────────────────────────────────────────────────────

class MindMapProvider extends ChangeNotifier {
  final List<MindMapPage> _pages = [];
  int _currentPageIndex = 0;
  String? _selectedNodeId;
  static const _storageKey = 'mindmap_pages_v3';
  final _uuid = const Uuid();

  double defaultTitleFontSize = 15.0;
  double defaultMemoFontSize = 15.0;
  final Set<String> _generatedVideoIds = {};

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
    _loadFromStorage();
    _loadFontSettings();
    _loadGeneratedIds();
    _loadVideoPositions();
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
    defaultMemoFontSize = prefs.getDouble('defaultMemoFontSize') ?? 15.0;
  }

  Future<void> _saveToStorage() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _storageKey, jsonEncode(_pages.map((p) => p.toJson()).toList()));
    await prefs.setDouble('defaultTitleFontSize', defaultTitleFontSize);
    await prefs.setDouble('defaultMemoFontSize', defaultMemoFontSize);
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
    _pages.removeAt(index);
    _currentPageIndex = _currentPageIndex.clamp(0, _pages.length - 1);
    _selectedNodeId = null;
    _saveToStorage();
    notifyListeners();
  }

  void selectNode(String? id) {
    _selectedNodeId = id;
    notifyListeners();
  }

  /// FABから呼ばれる：指定位置に単独ノードを追加
  void addNodeAtCenter(Offset position) {
    const nodeW = 140.0;
    const nodeH = 42.0;
    const gap = 24.0;
    const canvasW = 20000.0;
    const canvasH = 20000.0;
    final nodeMap = currentPage.nodes;

    Offset candidate = Offset(
      position.dx.clamp(gap, canvasW - nodeW - gap),
      position.dy.clamp(gap, canvasH - nodeH - gap),
    );
    for (int i = 0; i < 15; i++) {
      bool overlap = false;
      for (final n in nodeMap.values) {
        if ((candidate - n.position).distance < nodeH + gap) {
          overlap = true;
          break;
        }
      }
      if (!overlap) break;
      candidate = Offset(candidate.dx,
          (candidate.dy + nodeH + gap).clamp(gap, canvasH - nodeH - gap));
    }
    final newNode = MindMapNode(
      id: _uuid.v4(),
      title: '新しいノード',
      position: candidate,
      color: _childColor(),
    );
    nodeMap[newNode.id] = newNode;
    _selectedNodeId = newNode.id;
    _saveToStorage();
    notifyListeners();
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
    currentPage.connections.removeWhere((c) =>
        (c.fromId == id1 && c.toId == id2) ||
        (c.fromId == id2 && c.toId == id1));
    _saveToStorage();
    notifyListeners();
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
    currentPage.nodes[id] = node.copyWith(title: title);
    _saveToStorage();
    notifyListeners();
  }

  void updateNodePosition(String id, Offset position) {
    final node = currentPage.nodes[id];
    if (node == null) return;
    currentPage.nodes[id] = node.copyWith(position: position);
    _saveToStorage();
    notifyListeners();
  }

  void updateNodeMemo(String id, String memo) {
    final node = currentPage.nodes[id];
    if (node == null) return;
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
    currentPage.nodes[id] = node.copyWith(color: color);
    _saveToStorage();
    notifyListeners();
  }

  void updateNodeSize(String id, double width, double height) {
    final node = currentPage.nodes[id];
    if (node == null) return;
    currentPage.nodes[id] = node.copyWith(
      width: width.clamp(80.0, 300.0),
      height: height.clamp(36.0, 200.0),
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
    if (newIds.isEmpty) return ('', 0);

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
  (String, int, String?) addPlaylistNodes(String playlistId, List<String> videoIds,
      List<String> titles, Offset basePos,
      {required String parentNodeId, int startIndex = 0, int batchSize = 5}) {
    const gap = 16.0;
    final nodeMap = currentPage.nodes;

    if (videoIds.isEmpty) return ('', 0, null);

    final parentId = parentNodeId;
    final parentNode = nodeMap[parentId];

    final endIndex = (startIndex + batchSize).clamp(0, videoIds.length);
    final count = endIndex - startIndex;
    if (count <= 0) return (parentId, 0, null);

    // 仮ノードで合計高さを計算
    final tempNodes = <MindMapNode>[];
    for (int i = startIndex; i < endIndex; i++) {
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
    totalH += gap * (count - 1);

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

    final remaining = videoIds.length - endIndex;
    final displayed = endIndex;
    final total = videoIds.length;
    String? loadMoreNodeId;

    // 残りがある場合「次の5件を表示」ノードを配置
    if (remaining > 0) {
      final nextBatch = remaining.clamp(1, batchSize);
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

    return (parentId, remaining, loadMoreNodeId);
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
    nodeMap.remove(id);
    // このノードに関連するすべての接続を削除
    currentPage.connections
        .removeWhere((c) => c.fromId == id || c.toId == id);
    if (_selectedNodeId == id) _selectedNodeId = null;
    _saveToStorage();
    notifyListeners();
  }

  void clearCurrentPage() {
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

    _saveToStorage();
    notifyListeners();
  }

  /// ノードに添付ファイルを設定
  void updateNodeAttachment(String id, String path, String name) {
    final node = currentPage.nodes[id];
    if (node == null) return;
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
    for (int i = 0; i < 15; i++) {
      bool overlap = false;
      for (final n in nodeMap.values) {
        if ((candidate - n.position).distance < nodeH + gap) {
          overlap = true;
          break;
        }
      }
      if (!overlap) break;
      candidate = Offset(candidate.dx,
          (candidate.dy + nodeH + gap).clamp(gap, canvasH - nodeH - gap));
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
    nodeMap[newNode.id] = newNode;
    _selectedNodeId = newNode.id;
    _saveToStorage();
    notifyListeners();
  }
}
