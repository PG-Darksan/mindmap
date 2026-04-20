import 'dart:io';
import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:vector_math/vector_math_64.dart' show Quad;
import '../models/mind_map_node.dart';
import '../providers/mind_map_provider.dart';
import 'messaging_dialog.dart';
import '../widgets/connection_painter.dart';
import '../widgets/node_widget.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:open_filex/open_filex.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Windows専用WebView
import 'package:webview_windows/webview_windows.dart' as wv_win;
// デスクトップ ファイルドロップ（pubspec.yaml に desktop_drop: ^0.4.4 を追加）
import 'package:desktop_drop/desktop_drop.dart';

// モバイル: 8000px、デスクトップ: 12000px をベースとする
double get kCanvasBaseSize {
  if (kIsWeb) return 8000.0;
  try {
    if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
      return 12000.0;
    }
  } catch (_) {}
  return 8000.0;
}

/// ノードが端に近い場合にキャンバスを拡張する
double computeCanvasSize(Map<String, MindMapNode> nodes) {
  final base = kCanvasBaseSize;
  double maxExtent = base;
  for (final node in nodes.values) {
    // 端から800pxの余裕を持たせる
    final right = node.position.dx + node.width + 800;
    final bottom = node.position.dy + node.visualHeight + 800;
    if (right > maxExtent) maxExtent = right;
    if (bottom > maxExtent) maxExtent = bottom;
  }
  // 1000刻みで切り上げ（最大20000px）
  return ((maxExtent / 1000).ceil() * 1000).toDouble().clamp(base, 20000.0);
}

/// アンカーへのスナップ判定距離
const double _kAnchorSnapDist = 28.0;

class MindMapScreen extends StatefulWidget {
  const MindMapScreen({super.key});
  @override
  State<MindMapScreen> createState() => _MindMapScreenState();
}

class _MindMapScreenState extends State<MindMapScreen> {
  final Map<String, TransformationController> _controllers = {};
  // キーボードショートカット用フォーカスノード
  final FocusNode _keyboardFocusNode = FocusNode();
  // Scaffold を外部から操作するためのキー（ドロワー開閉など）
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  // InteractiveViewer 自体ではなく、その内側の Stack に付ける
  final GlobalKey _canvasKey = GlobalKey();

  // moveMode（長押し後の移動モード）
  String? _moveModeNodeId;
  Offset? _movingPos;
  Offset? _moveDragAnchor;
  int? _movingPointerId;

  // スナップ情報
  SnapTarget? _currentSnap;

  // アクションOverlay
  String? _actionNodeId;
  OverlayEntry? _overlayEntry;

  // ── ノード検索
  bool _searchVisible = false;
  bool _searchReplaceExpanded = false;
  String _searchQuery = '';
  List<String> _searchResultIds = [];
  int _searchResultIndex = 0;
  final TextEditingController _searchCtrl = TextEditingController();
  final TextEditingController _replaceCtrl = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  final FocusNode _replaceFocusNode = FocusNode();

  // 選択中の接続（複数選択対応）
  final Set<NodeConnection> _selectedConnections = {};

  // Ctrl+クリックで複数接続選択した最後の位置（Ctrlリリース時のメニュー表示用）
  Offset? _lastCtrlConnectionTapPos;
  bool _connOverlayPendingOnCtrlUp = false;
  bool _connOverlayIsMulti = false; // true のとき全体設定を表示

  // オーバーレイ閉じクリックによる誤解除を防ぐフラグ
  // _removeOverlay() 呼び出し直後のタップは範囲解除としてカウントしない
  bool _suppressNextRangeDeselect = false;

  // クリップボード（同ページ内コピペ用）
  Set<String> _clipboard = {};
  List<NodeConnection> _clipboardConnections = [];

  // PC版：何もない場所を長押しドラッグで範囲選択
  bool _canvasLongPressActive = false;
  Offset? _canvasLongPressStart;

  // 範囲選択モード
  bool _rangeSelectMode = false;
  final Set<String> _rangeSelectedIds = {};
  Offset? _rangeStart;
  Offset? _rangeEnd;

  // 範囲選択ドラッグ移動
  bool _rangeDragging = false;
  Offset? _rangeDragAnchor;
  Offset _rangeDragDelta = Offset.zero;

  // 兄弟スナップガイド（ドラッグ中に子ノードと平行になった場合）
  String? _siblingGuideParentId;
  Offset? _siblingGuidePos;

  // スクロール固定
  // ↔ボタンON(_lockH=true) → 横方向の移動を固定（上下のみ動ける）
  // ↕ボタンON(_lockV=true) → 縦方向の移動を固定（左右のみ動ける）
  // デフォルト: ↕がON → 上下固定 → 左右のみ動ける
  bool _lockH = false;
  bool _lockV = false;
  bool _lockScale = true;

  // 中央表示の基準ノードID
  String? _centerTargetNodeId;

  // 基準位置
  Offset _referencePos = const Offset(900, 900);
  /// ページIDごとの基準位置
  final Map<String, Offset> _pageReferencePositions = {};
  // 基準位置マーカーの一時表示
  bool _showRefMarker = false;
  // 基準位置設定モード（次のタップで基準位置を設定）
  bool _settingRefMode = false;

  // 下部ツールバー開閉
  bool _bottomBarOpen = true;

  // ファイルドロップ中
  bool _isDroppingFile = false;



  // プレイリスト「続きを出す」ノード情報
  final Map<String, _PlaylistLoadMoreData> _playlistLoadMoreInfo = {};

  // PC版：拡大率（%単位、例: 70 = 70%）
  int _scalePercent = 100;

  // ドラッグ中の画面端自動スクロール
  Timer? _edgeScrollTimer;
  Offset? _lastDragGlobalPos;
  TransformationController? _edgeScrollCtrl;

  bool get _pauseViewer =>
      _moveModeNodeId != null || _rangeStart != null || _rangeDragging ||
      _canvasLongPressActive;

  // PC版ではピンチ/スクロールによるスケール変更を常に無効
  bool get _effectiveLockScale => _isDesktop ? true : _lockScale;

  static bool get _isDesktop =>
      !kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

  @override
  void initState() {
    super.initState();
    _loadReferencePositions();
    WidgetsBinding.instance.addPostFrameCallback((_) => _centerOnRoot());
    // ページ切替時に自動で基準位置を中央に
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final provider = context.read<MindMapProvider>();
      _lastPageIndexForCenter = provider.currentPageIndex;
      provider.addListener(_onProviderChangedForPageSwitch);
    });
  }

  int _lastPageIndexForCenter = 0;
  void _onProviderChangedForPageSwitch() {
    if (!mounted) return;
    final provider = context.read<MindMapProvider>();
    if (provider.currentPageIndex != _lastPageIndexForCenter) {
      _lastPageIndexForCenter = provider.currentPageIndex;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _centerOnRoot();
      });
    }
  }

  Future<void> _loadReferencePositions() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final str = prefs.getString('pageReferencePositions');
      if (str == null) return;
      final map = jsonDecode(str) as Map<String, dynamic>;
      _pageReferencePositions.clear();
      for (final e in map.entries) {
        final v = e.value as List<dynamic>;
        _pageReferencePositions[e.key] = Offset(
            (v[0] as num).toDouble(), (v[1] as num).toDouble());
      }
      if (mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _centerOnRoot());
      }
    } catch (_) {}
  }

  Future<void> _saveReferencePositions() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final map = <String, List<double>>{};
      for (final e in _pageReferencePositions.entries) {
        map[e.key] = [e.value.dx, e.value.dy];
      }
      await prefs.setString('pageReferencePositions', jsonEncode(map));
    } catch (_) {}
  }

  @override
  void dispose() {
    _edgeScrollTimer?.cancel();
    _overlayEntry?.remove();
    try {
      context.read<MindMapProvider>()
          .removeListener(_onProviderChangedForPageSwitch);
    } catch (_) {}
    _keyboardFocusNode.dispose();
    _searchCtrl.dispose();
    _replaceCtrl.dispose();
    _searchFocusNode.dispose();
    _replaceFocusNode.dispose();
    for (final c in _controllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  // ─── TransformationController ────────────────────────────────────────────

  /// デフォルトの拡大率
  /// PC: 100% = scale 0.75 / モバイル: 100% = scale 0.50
  static double get _baseScale => _isDesktop ? 0.9375 : 0.50;
  static double get _kDefaultScale => _baseScale; // 100%

  /// %表示値 → 実際のスケール値
  double _percentToScale(int percent) => percent / 100.0 * _baseScale;

  /// 実際のスケール値 → %表示値
  int _scaleToPercent(double scale) => (scale / _baseScale * 100).round();

  TransformationController _ctrlFor(String pageId) {
    if (!_controllers.containsKey(pageId)) {
      final c = TransformationController();
      _controllers[pageId] = c;
      c.value = _matrixFor(const Offset(900, 900), _kDefaultScale);
      c.addListener(() => _onTransformChanged(c));
    }
    return _controllers[pageId]!;
  }

  Matrix4? _lastMatrix;
  void _onTransformChanged(TransformationController ctrl) {
    if (_lastMatrix == null) {
      _lastMatrix = ctrl.value.clone();
      return;
    }
    if (!_lockH && !_lockV && !_lockScale) {
      _lastMatrix = ctrl.value.clone();
      // ジェスチャーでスケールが変わったら表示値も更新
      final s = ctrl.value.getMaxScaleOnAxis();
      final percent = _scaleToPercent(s).clamp(50, 150);
      if (percent != _scalePercent) {
        _scalePercent = percent;
        // setStateはリスナー内で直接呼べないのでpostFrameCallbackで
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) setState(() {});
        });
      }
      return;
    }
    final cur = ctrl.value;
    final prev = _lastMatrix!;
    final curTx = cur.getTranslation();
    final prevTx = prev.getTranslation();
    bool needFix = false;
    double tx = curTx.x, ty = curTx.y;

    // ↔ON → 横方向固定 → xを元に戻す
    if (_lockH && (curTx.x - prevTx.x).abs() > 0.01) {
      tx = prevTx.x;
      needFix = true;
    }
    // ↕ON → 縦方向固定 → yを元に戻す
    if (_lockV && (curTx.y - prevTx.y).abs() > 0.01) {
      ty = prevTx.y;
      needFix = true;
    }

    // 拡大率固定: scaleが変わったら元に戻す
    if (_effectiveLockScale) {
      final curScale = cur.getMaxScaleOnAxis();
      final prevScale = prev.getMaxScaleOnAxis();
      if ((curScale - prevScale).abs() > 0.001) {
        ctrl.value = prev;
        _lastMatrix = prev.clone();
        return;
      }
    } else {
      // スケールフリー時は表示値を更新
      final s = cur.getMaxScaleOnAxis();
      final percent = _scaleToPercent(s).clamp(50, 150);
      if (percent != _scalePercent) {
        _scalePercent = percent;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) setState(() {});
        });
      }
    }

    if (needFix) {
      final fixed = Matrix4.copy(cur);
      fixed.setTranslationRaw(tx, ty, 0);
      ctrl.value = fixed;
    }
    _lastMatrix = ctrl.value.clone();
  }

  Matrix4 _matrixFor(Offset p, [double? scale]) {
    final sc = scale ?? _kDefaultScale;
    final sz =
        View.of(context).physicalSize / View.of(context).devicePixelRatio;
    final tx = sz.width / 2 - (p.dx + 80) * sc;
    final ty = sz.height / 2 - (p.dy + 28) * sc;
    return Matrix4.identity()
      ..translate(tx, ty)
      ..scale(sc);
  }

  void _centerOnRoot() {
    final provider = context.read<MindMapProvider>();
    if (provider.pages.isEmpty) return;
    final scale = _percentToScale(_scalePercent);
    final pageId = provider.currentPage.id;
    // ページごとの基準位置があればそれを使う
    final refPos = _pageReferencePositions[pageId] ?? _referencePos;
    _ctrlFor(pageId).value = _matrixFor(refPos, scale);
  }

  /// PC版：拡大率をパーセントで変更（現在の表示中心を維持）
  void _applyScale(int percent) {
    final scale = _percentToScale(percent);
    setState(() => _scalePercent = percent);
    final provider = context.read<MindMapProvider>();
    if (provider.pages.isEmpty) return;
    final ctrl = _ctrlFor(provider.currentPage.id);
    final s = View.of(context).physicalSize / View.of(context).devicePixelRatio;
    // 現在の画面中央のキャンバス座標を保持したままスケール変更
    final currentMatrix = ctrl.value;
    final prevScale = currentMatrix.getMaxScaleOnAxis();
    final tx = currentMatrix.getTranslation().x;
    final ty = currentMatrix.getTranslation().y;
    // 画面中央のキャンバス座標
    final cx = (s.width / 2 - tx) / prevScale;
    final cy = (s.height / 2 - ty) / prevScale;
    // 新しいtranslation
    final newTx = s.width / 2 - cx * scale;
    final newTy = s.height / 2 - cy * scale;
    final newMatrix = Matrix4.identity()
      ..translate(newTx, newTy)
      ..scale(scale);
    ctrl.value = newMatrix;
    _lastMatrix = newMatrix.clone();
  }

  /// PC版：拡大率入力ダイアログ
  void _showScaleInputDialog() {
    final ctrl = TextEditingController(text: _scalePercent.toString());
    showDialog(
      context: context,
      builder: (dctx) => AlertDialog(
        backgroundColor: const Color(0xFF2A2A3E),
        title: const Text('拡大率を指定',
            style: TextStyle(color: Colors.white, fontSize: 14)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          keyboardType: TextInputType.number,
          style: const TextStyle(color: Colors.white, fontSize: 16),
          decoration: InputDecoration(
            filled: true,
            fillColor: Colors.white.withValues(alpha: 0.07),
            suffixText: '%',
            suffixStyle: const TextStyle(color: Colors.white54),
            hintText: '例: 100',
            hintStyle: const TextStyle(color: Colors.white38),
            border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: BorderSide.none),
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          ),
          onSubmitted: (v) {
            final val = int.tryParse(v.trim());
            if (val != null && val > 0) {
              Navigator.pop(dctx);
              _applyScale(val);
            }
          },
        ),
        actions: [
          // プリセットボタン
          Wrap(
            spacing: 6,
            children: [50, 75, 100, 120, 150].map((p) => GestureDetector(
              onTap: () {
                Navigator.pop(dctx);
                _applyScale(p);
              },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: const Color(0xFF6C63FF).withValues(alpha: 0.25),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text('$p%',
                    style: const TextStyle(color: Colors.white70, fontSize: 12)),
              ),
            )).toList(),
          ),
          const SizedBox(height: 4),
          Row(mainAxisAlignment: MainAxisAlignment.end, children: [
            TextButton(
                onPressed: () => Navigator.pop(dctx),
                child: const Text('キャンセル',
                    style: TextStyle(color: Colors.white54))),
            ElevatedButton(
              onPressed: () {
                final val = int.tryParse(ctrl.text.trim());
                if (val != null && val > 0) {
                  Navigator.pop(dctx);
                  _applyScale(val);
                }
              },
              style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF6C63FF)),
              child: const Text('適用'),
            ),
          ]),
        ],
      ),
    );
  }

  // ─── 座標変換 ────────────────────────────────────────────────────────────

  Offset _globalToCanvas(Offset globalPos, TransformationController ctrl) {
    // canvasKey は InteractiveViewer 内の Stack に付いているためキャンバス座標系と一致
    final box = _canvasKey.currentContext?.findRenderObject() as RenderBox?;
    if (box != null) {
      return box.globalToLocal(globalPos);
    }
    // フォールバック
    return MatrixUtils.transformPoint(Matrix4.inverted(ctrl.value), globalPos);
  }

  Offset _canvasToGlobal(Offset canvasPos, TransformationController ctrl) {
    final box = _canvasKey.currentContext?.findRenderObject() as RenderBox?;
    if (box != null) {
      return box.localToGlobal(canvasPos);
    }
    return MatrixUtils.transformPoint(ctrl.value, canvasPos);
  }

  // ─── 長押しドラッグハンドラ（長押しと同時にそのままドラッグ） ─────────────

  /// 長押し開始：ムーブモード突入＋ドラッグアンカー設定
  void _onLongPressNodeStart(
      String nodeId, Offset globalPos, TransformationController ctrl) {
    _removeOverlay();
    final provider = context.read<MindMapProvider>();
    final node = provider.nodes[nodeId];
    if (node == null) return;
    final canvasPos = _globalToCanvas(globalPos, ctrl);
    setState(() {
      _moveModeNodeId = nodeId;
      _selectedConnections.clear();
      _moveDragAnchor = canvasPos - node.position;
      _movingPos = node.position;
    });
    // エッジスクロールタイマー開始
    _lastDragGlobalPos = globalPos;
    _edgeScrollCtrl = ctrl;
    _startEdgeScrollTimer();
  }

  /// 長押しドラッグ中：位置とスナップ更新
  void _onLongPressNodeMove(Offset globalPos, TransformationController ctrl) {
    if (_moveModeNodeId == null || _moveDragAnchor == null) return;
    final canvasPos = _globalToCanvas(globalPos, ctrl);
    final newPos = canvasPos - _moveDragAnchor!;
    final clampedPos = Offset(
      newPos.dx.clamp(0.0, 20000.0),
      newPos.dy.clamp(0.0, 20000.0),
    );
    final provider = context.read<MindMapProvider>();
    final snap = _detectAnchorSnap(clampedPos, _moveModeNodeId!, provider);

    // 兄弟スナップ検出（アンカースナップがない場合のみ）
    String? sibParent;
    Offset? sibPos;
    if (snap == null) {
      final sibResult =
          _detectSiblingSnap(clampedPos, _moveModeNodeId!, provider);
      sibParent = sibResult?.$1;
      sibPos = sibResult?.$2;
    }

    setState(() {
      _movingPos = sibPos ?? clampedPos;
      _currentSnap = snap;
      _siblingGuideParentId = sibParent;
      _siblingGuidePos = sibPos;
    });

    // 画面端に近づいたらビューポートを自動スクロール
    _autoScrollIfNeeded(globalPos, ctrl);
  }

  /// カーソル位置を更新（onPanUpdateから呼ばれる）
  void _autoScrollIfNeeded(Offset globalPos, TransformationController ctrl) {
    _lastDragGlobalPos = globalPos;
    _edgeScrollCtrl = ctrl;
    _startEdgeScrollTimer();
  }

  /// エッジスクロールタイマーを開始
  void _startEdgeScrollTimer() {
    if (_edgeScrollTimer != null && _edgeScrollTimer!.isActive) return;
    _edgeScrollTimer = Timer.periodic(
      const Duration(milliseconds: 16),
      (_) => _performEdgeScroll(),
    );
  }

  /// タイマーで呼ばれる：カーソル位置に基づいてスクロール
  void _performEdgeScroll() {
    final pos = _lastDragGlobalPos;
    final ctrl = _edgeScrollCtrl;
    if (pos == null || ctrl == null) {
      _stopEdgeScroll();
      return;
    }
    // ドラッグが終了していたら停止
    if (!_rangeDragging && _moveModeNodeId == null) {
      _stopEdgeScroll();
      return;
    }

    final mq = MediaQuery.of(context);
    final screenW = mq.size.width;
    final screenH = mq.size.height;
    // モバイルは指でエッジが見えにくいのでマージン・速度を拡大
    final double margin = _isDesktop ? 50.0 : 80.0;
    final double speed = _isDesktop ? 10.0 : 16.0;

    double dx = 0;
    double dy = 0;

    if (pos.dx < margin) {
      dx = speed * ((margin - pos.dx) / margin);
    } else if (pos.dx > screenW - margin) {
      dx = -speed * ((pos.dx - (screenW - margin)) / margin);
    }
    if (pos.dy < margin) {
      dy = speed * ((margin - pos.dy) / margin);
    } else if (pos.dy > screenH - margin) {
      dy = -speed * ((pos.dy - (screenH - margin)) / margin);
    }

    if (dx == 0 && dy == 0) return;

    final current = ctrl.value.clone();
    current.translate(dx, dy);
    ctrl.value = current;
    _lastMatrix = ctrl.value.clone();

    // 範囲ドラッグ中はdeltaも更新（ビューがスクロールした分ノードも追従）
    if (_rangeDragging && _rangeDragAnchor != null) {
      final scale = ctrl.value.getMaxScaleOnAxis();
      setState(() {
        _rangeDragDelta = Offset(
          _rangeDragDelta.dx - dx / scale,
          _rangeDragDelta.dy - dy / scale,
        );
      });
    } else if (_moveModeNodeId != null && _movingPos != null) {
      final scale = ctrl.value.getMaxScaleOnAxis();
      setState(() {
        _movingPos = Offset(
          _movingPos!.dx - dx / scale,
          _movingPos!.dy - dy / scale,
        );
      });
    }
  }

  /// 自動スクロールタイマー停止
  void _stopEdgeScroll() {
    _edgeScrollTimer?.cancel();
    _edgeScrollTimer = null;
    _lastDragGlobalPos = null;
    _edgeScrollCtrl = null;
  }

  /// 長押しドラッグ終了：ノード位置確定・接続処理
  void _onLongPressNodeEnd() {
    _stopEdgeScroll();
    final nodeId = _moveModeNodeId;
    final pos = _movingPos;
    final snap = _currentSnap;
    final sibParent = _siblingGuideParentId;
    final sibPos = _siblingGuidePos;
    setState(() {
      _moveModeNodeId = null;
      _movingPos = null;
      _currentSnap = null;
      _moveDragAnchor = null;
      _movingPointerId = null;
      _siblingGuideParentId = null;
      _siblingGuidePos = null;
    });
    if (nodeId == null) return;
    final provider = context.read<MindMapProvider>();
    if (snap != null) {
      // 既存ノード（snap.nodeId）= 親, ドラッグノード = 子
      provider.connectNodes(
          snap.nodeId, nodeId, snap.toAnchor, snap.fromAnchor);
      if (pos != null) {
        final adjusted = _ensureSpacing(
            nodeId, snap.nodeId, snap.fromAnchor, pos, provider);
        provider.updateNodePosition(nodeId, adjusted);
        provider.pushSurroundingNodes(nodeId);
      }
    } else if (sibParent != null && sibPos != null) {
      // 兄弟スナップ：親ノードに子として接続
      final parent = provider.nodes[sibParent];
      if (parent != null) {
        provider.connectNodes(
            sibParent, nodeId, AnchorDirection.east, AnchorDirection.west);
        provider.updateNodePosition(nodeId, sibPos);
        provider.pushSurroundingNodes(nodeId);
      }
    } else if (pos != null) {
      provider.updateNodePosition(nodeId, pos);
      provider.pushSurroundingNodes(nodeId);
    }

    // ── ドロップ後、付箋エリアに入ったかチェック ──
    if (pos != null && provider.namedGroups.isNotEmpty) {
      final dropNode = provider.nodes[nodeId];
      if (dropNode != null) {
        _checkDropIntoGroup(nodeId, dropNode, provider);
        _checkDraggedOutOfGroup(nodeId, dropNode, provider);
      }
    }
  }

  /// ノードが所属グループの外にドロップされたとき解除確認を表示
  void _checkDraggedOutOfGroup(String nodeId, MindMapNode droppedNode,
      MindMapProvider provider) {
    const pad = 14.0;
    const labelH = 26.0;
    final bounds = _GroupBackgroundPainter.computeBounds(
        provider.namedGroups,
        provider.nodes,
        _groupColorOverrides(provider),
        _groupFontSizeOverrides(provider),
        _groupFontFamilyOverrides(provider),
        _groupPaddingOverrides(provider));

    for (final b in bounds) {
      // このグループのメンバーでない場合はスキップ
      if (!b.nodeIds.contains(nodeId)) continue;

      final groupRect = Rect.fromLTRB(
        b.minX - pad,
        b.minY - pad - labelH,
        b.maxX + pad,
        b.maxY + pad,
      );
      final nodeCenterX = droppedNode.position.dx + droppedNode.width / 2;
      final nodeCenterY =
          droppedNode.position.dy + droppedNode.visualHeight / 2;

      // グループ外にドロップされた場合
      if (!groupRect.contains(Offset(nodeCenterX, nodeCenterY))) {
        final groupName = b.name;
        final displayName = groupName.isEmpty ? '（名前なし）' : groupName;

        showDialog(
          context: context,
          barrierColor: Colors.black38,
          builder: (dctx) => AlertDialog(
            backgroundColor: const Color(0xFF2A2A3E),
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
                side: BorderSide(
                    color: Colors.redAccent.withValues(alpha: 0.4))),
            title: const Row(children: [
              Icon(Icons.label_off_rounded,
                  color: Colors.redAccent, size: 20),
              SizedBox(width: 8),
              Expanded(
                child: Text('グループから外す',
                    style: TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.bold)),
              ),
            ]),
            content: Text(
              '付箋「$displayName」の外にドロップしました。\nこのノードをグループから外しますか？',
              style: const TextStyle(color: Colors.white70, fontSize: 13),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dctx),
                child: const Text('キャンセル',
                    style: TextStyle(color: Colors.white54)),
              ),
              ElevatedButton.icon(
                onPressed: () {
                  Navigator.pop(dctx);
                  final updatedIds = Set<String>.of(b.nodeIds)..remove(nodeId);
                  if (updatedIds.isEmpty) {
                    provider.removeNamedGroup(groupName);
                  } else {
                    provider.setNamedGroup(groupName, updatedIds);
                  }
                },
                icon: const Icon(Icons.label_off_rounded, size: 16),
                label: const Text('外す'),
                style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.redAccent),
              ),
            ],
          ),
        );
        break; // 最初に見つかったグループのみ
      }
    }
  }

  /// ノードが付箋エリア内にドロップされた場合に参加確認を表示
  void _checkDropIntoGroup(String nodeId, MindMapNode droppedNode,
      MindMapProvider provider) {
    const pad = 14.0;
    const labelH = 26.0;
    final bounds = _GroupBackgroundPainter.computeBounds(
        provider.namedGroups,
        provider.nodes,
        _groupColorOverrides(provider),
        _groupFontSizeOverrides(provider),
        _groupFontFamilyOverrides(provider),
        _groupPaddingOverrides(provider));

    for (final b in bounds) {
      // すでにそのグループのメンバーなら何もしない
      if (b.nodeIds.contains(nodeId)) continue;

      final groupRect = Rect.fromLTRB(
        b.minX - pad,
        b.minY - pad - labelH,
        b.maxX + pad,
        b.maxY + pad,
      );
      final nodeCenterX = droppedNode.position.dx + droppedNode.width / 2;
      final nodeCenterY =
          droppedNode.position.dy + droppedNode.visualHeight / 2;

      if (groupRect.contains(Offset(nodeCenterX, nodeCenterY))) {
        final groupName = b.name;
        final displayName = groupName.isEmpty ? '（名前なし）' : groupName;

        showDialog(
          context: context,
          barrierColor: Colors.black38,
          builder: (dctx) => AlertDialog(
            backgroundColor: const Color(0xFF2A2A3E),
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
                side: BorderSide(
                    color: const Color(0xFFFFB347).withValues(alpha: 0.5))),
            title: Row(children: [
              const Icon(Icons.label_rounded,
                  color: Color(0xFFFFB347), size: 20),
              const SizedBox(width: 8),
              const Expanded(
                child: Text('グループに追加',
                    style: TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.bold)),
              ),
            ]),
            content: Text(
              '付箋「$displayName」の範囲内にドロップしました。\nこのノードをグループに追加しますか？',
              style: const TextStyle(color: Colors.white70, fontSize: 13),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dctx),
                child: const Text('キャンセル',
                    style: TextStyle(color: Colors.white54)),
              ),
              ElevatedButton.icon(
                onPressed: () {
                  Navigator.pop(dctx);
                  final updatedIds = Set<String>.of(b.nodeIds)..add(nodeId);
                  provider.setNamedGroup(groupName, updatedIds);
                },
                icon: const Icon(Icons.add_rounded, size: 16),
                label: const Text('追加する'),
                style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFFFFB347)),
              ),
            ],
          ),
        );
        break; // 最初に見つかったグループのみ
      }
    }
  }

  // ─── moveMode 専用ポインターハンドラ（外部タップによるキャンセル用） ────────

  void _onMoveModePointerDown(PointerDownEvent e,
      TransformationController ctrl, MindMapProvider provider) {
    // ムーブモード中に別の指でタップされたらリセット
    if (_moveModeNodeId != null && _movingPointerId != null &&
        _movingPointerId != e.pointer) {
      _resetInteractionState();
    }
  }

  void _onMoveModePointerMove(
      PointerMoveEvent e, TransformationController ctrl) {
    // onLongPressMoveUpdate で処理するため不要
  }

  void _onMoveModePointerUp(PointerUpEvent e) {
    // onLongPressEnd で処理するため不要
  }

  void _onMoveModePointerCancel(PointerCancelEvent e) {
    // onLongPressEnd で処理するため不要
  }

  // ─── 4方向アンカーのスナップ判定 ────────────────────────────────────────

  SnapTarget? _detectAnchorSnap(
      Offset draggedPos, String draggedId, MindMapProvider provider) {
    final nodes = provider.nodes;
    final me = nodes[draggedId];
    if (me == null) return null;

    // ドラッグ中のノードの仮アンカー位置を計算
    final myNode = me.copyWith(position: draggedPos);

    SnapTarget? best;
    double bestDist = _kAnchorSnapDist;

    for (final other in nodes.values) {
      if (other.id == draggedId) continue;

      // ノードのanchorModeで許可された方向のみチェック
      final myDirs = anchorsForMode(myNode.anchorMode);
      for (final myDir in myDirs) {
        final myAnchor = myNode.anchorPoint(myDir);
        final otherDirs = anchorsForMode(other.anchorMode);
        for (final otherDir in otherDirs) {
          final otherAnchor = other.anchorPoint(otherDir);
          final dist = (myAnchor - otherAnchor).distance;
          if (dist < _kAnchorSnapDist && dist < bestDist) {
            bestDist = dist;
            best = SnapTarget(
              nodeId: other.id,
              fromAnchor: myDir,
              toAnchor: otherDir,
            );
          }
        }
      }
    }
    return best;
  }

  // ─── 兄弟スナップ検出 ──────────────────────────────────────────────────────
  /// 既存の子ノードと平行に並んだ場合に、同じ親の子ノードとしてスナップ
  /// 戻り値: (parentId, snapPosition) or null
  (String, Offset)? _detectSiblingSnap(
      Offset draggedPos, String draggedId, MindMapProvider provider) {
    // 配置候補（スナップ）が無効ならスナップしない
    if (!provider.snapEnabled) return null;

    final nodes = provider.nodes;
    final conns = provider.connections;
    final me = nodes[draggedId];
    if (me == null) return null;

    const double alignThreshold = 30.0; // 平行判定の許容範囲(px)
    const double siblingGap = 20.0; // 兄弟ノード間のギャップ

    // 全接続を走査し、既存の子ノードと平行かチェック
    for (final conn in conns) {
      final child = nodes[conn.toId];
      final parent = nodes[conn.fromId];
      if (child == null || parent == null) continue;
      if (child.id == draggedId || parent.id == draggedId) continue;

      // 子ノードのX座標と近いか（縦方向で平行に並んでいるか）
      final dx = (draggedPos.dx - child.position.dx).abs();
      if (dx < alignThreshold) {
        // 近い → 子ノードの上か下にスナップ位置を提案
        final myCenter = draggedPos.dy + me.visualHeight / 2;
        final childCenter = child.position.dy + child.visualHeight / 2;

        Offset snapPos;
        if (myCenter < childCenter) {
          // 上にスナップ（ドラッグノードのvisualHeight分上に）
          snapPos = Offset(child.position.dx,
              child.position.dy - me.visualHeight - siblingGap);
        } else {
          // 下にスナップ（子ノードのvisualHeight分下に）
          snapPos = Offset(child.position.dx,
              child.position.dy + child.visualHeight + siblingGap);
        }

        // 距離が近ければスナップ
        final dist = (draggedPos - snapPos).distance;
        if (dist < 60.0) {
          return (conn.fromId, snapPos);
        }
      }

      // 子ノードのY座標と近いか（横方向で平行に並んでいるか）
      final dy = (draggedPos.dy - child.position.dy).abs();
      if (dy < alignThreshold) {
        final myCenter = draggedPos.dx + me.width / 2;
        final childCenter = child.position.dx + child.width / 2;

        Offset snapPos;
        if (myCenter < childCenter) {
          snapPos = Offset(child.position.dx - me.width - siblingGap,
              child.position.dy);
        } else {
          snapPos = Offset(child.position.dx + child.width + siblingGap,
              child.position.dy);
        }

        final dist = (draggedPos - snapPos).distance;
        if (dist < 60.0) {
          return (conn.fromId, snapPos);
        }
      }
    }
    return null;
  }

  // ─── 接続時にノード間の距離確保 ──────────────────────────────────────────

  Offset _ensureSpacing(String draggedId, String targetId,
      AnchorDirection draggedAnchor, Offset currentPos,
      MindMapProvider provider) {
    final target = provider.nodes[targetId];
    final dragged = provider.nodes[draggedId];
    if (target == null || dragged == null) return currentPos;

    const double minGap = 60.0;
    final targetVH = target.visualHeight;
    final draggedVH = dragged.visualHeight;
    Offset adjusted = currentPos;

    switch (draggedAnchor) {
      case AnchorDirection.west:
        final need = target.position.dx + target.width + minGap;
        if (currentPos.dx < need) {
          adjusted = Offset(need, currentPos.dy);
        }
        break;
      case AnchorDirection.east:
        final need = target.position.dx - dragged.width - minGap;
        if (currentPos.dx > need) {
          adjusted = Offset(need, currentPos.dy);
        }
        break;
      case AnchorDirection.north:
        final need = target.position.dy + targetVH + minGap;
        if (currentPos.dy < need) {
          adjusted = Offset(currentPos.dx, need);
        }
        break;
      case AnchorDirection.south:
        final need = target.position.dy - draggedVH - minGap;
        if (currentPos.dy > need) {
          adjusted = Offset(currentPos.dx, need);
        }
        break;
      case AnchorDirection.northEast:
      case AnchorDirection.southEast:
        final needX = target.position.dx - dragged.width - minGap;
        if (currentPos.dx > needX) {
          adjusted = Offset(needX, currentPos.dy);
        }
        break;
      case AnchorDirection.northWest:
      case AnchorDirection.southWest:
        final needX = target.position.dx + target.width + minGap;
        if (currentPos.dx < needX) {
          adjusted = Offset(needX, currentPos.dy);
        }
        break;
    }

    // 他ノードとの重なりチェック＆回避
    adjusted = _avoidOverlap(nodeId: draggedId, pos: adjusted,
        w: dragged.width, vh: draggedVH, provider: provider);

    return Offset(
      adjusted.dx.clamp(0.0, 20000.0),
      adjusted.dy.clamp(0.0, 20000.0),
    );
  }

  /// 他ノードとの重なりを回避する
  Offset _avoidOverlap({
    required String nodeId,
    required Offset pos,
    required double w,
    required double vh,
    required MindMapProvider provider,
  }) {
    const double pad = 16.0; // ノード間の最小余白
    Offset adjusted = pos;
    for (int attempt = 0; attempt < 20; attempt++) {
      bool overlapped = false;
      for (final other in provider.nodes.values) {
        if (other.id == nodeId) continue;
        final ovh = other.visualHeight;
        // 矩形の重なり判定（pad分の余白込み）
        if (adjusted.dx < other.position.dx + other.width + pad &&
            adjusted.dx + w + pad > other.position.dx &&
            adjusted.dy < other.position.dy + ovh + pad &&
            adjusted.dy + vh + pad > other.position.dy) {
          // 下にずらす（相手ノードの下端 + 余白）
          adjusted = Offset(adjusted.dx,
              other.position.dy + ovh + pad);
          overlapped = true;
          break;
        }
      }
      if (!overlapped) break;
    }
    return adjusted;
  }

  // ─── Overlay（アクションボタン） ─────────────────────────────────────────

  // ─── PC版：WebViewダイアログ（YouTube/検索） ────────────────────────────

  Future<void> _showWebDialog(BuildContext ctx, String url,
      {List<String> playlist = const [], int startIndex = 0}) {
    return showDialog(
      context: ctx,
      barrierColor: Colors.black.withValues(alpha: 0.85),
      builder: (dctx) {
        final mq = MediaQuery.of(ctx);
        const titleBarH = 44.0; // タイトルバーの高さ
        final maxW = mq.size.width - 40;
        final maxH = mq.size.height - 40;
        // 16:9に合わせたサイズを計算
        double w = maxW.clamp(600.0, 1400.0);
        double videoH = w * 9 / 16;
        double h = videoH + titleBarH;
        // 高さがはみ出す場合は高さ基準で幅を逆算
        if (h > maxH) {
          h = maxH;
          videoH = h - titleBarH;
          w = videoH * 16 / 9;
        }
        return Dialog(
          backgroundColor: Colors.transparent,
          insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 20),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: SizedBox(
              width: w,
              height: h,
              child: _WindowsWebViewSheet(
                url: url,
                playlist: playlist,
                startIndex: startIndex,
              ),
            ),
          ),
        );
      },
    );
  }

  void _showActionButtons(String nodeId, TransformationController ctrl) {
    _removeOverlay();
    setState(() => _actionNodeId = nodeId);

    final provider = context.read<MindMapProvider>();
    final node = provider.nodes[nodeId];
    if (node == null) return;

    final mq = MediaQuery.of(context);
    final screenW = mq.size.width;
    final screenH = mq.size.height;

    var screenTop = _canvasToGlobal(
        Offset(node.position.dx + node.width / 2, node.position.dy), ctrl);
    var screenBottom = _canvasToGlobal(
        Offset(node.position.dx + node.width / 2,
            node.position.dy + node.visualHeight),
        ctrl);

    // 画面範囲内にクランプ（NaN/Infinity対策含む）
    screenTop = Offset(
      screenTop.dx.isFinite ? screenTop.dx.clamp(0.0, screenW) : screenW / 2,
      screenTop.dy.isFinite ? screenTop.dy.clamp(0.0, screenH) : screenH / 3,
    );
    screenBottom = Offset(
      screenBottom.dx.isFinite ? screenBottom.dx.clamp(0.0, screenW) : screenW / 2,
      screenBottom.dy.isFinite ? screenBottom.dy.clamp(0.0, screenH) : screenH / 2,
    );

    _overlayEntry = OverlayEntry(
      builder: (_) => _ActionOverlay(
        screenTopPos: screenTop,
        screenBottomPos: screenBottom,
        onClose: _removeOverlay,
        onEdit: () {
          _removeOverlay();
          final n = context.read<MindMapProvider>().nodes[nodeId];
          if (n != null) _startInlineTitleEdit(context, n);
        },
        onMemo: () {
          _removeOverlay();
          final n = context.read<MindMapProvider>().nodes[nodeId];
          if (n != null) _editMemo(context, n);
        },
        onLink: () {
          _removeOverlay();
          final n = context.read<MindMapProvider>().nodes[nodeId];
          if (n != null) _editLink(context, n);
        },
        onDelete: () {
          _removeOverlay();
          _deleteNodeWithChildCheck(context, nodeId);
        },
        onColor: (color) {
          context.read<MindMapProvider>().updateNodeColor(nodeId, color);
        },
        onCollapse: () {
          _removeOverlay();
          context.read<MindMapProvider>().toggleNodeCollapsed(nodeId);
        },
        onSizeChanged: (w, h) {
          context.read<MindMapProvider>().updateNodeSize(nodeId, w, h);
        },
        onTitleFontSizeChanged: (v) {
          context.read<MindMapProvider>().updateNodeTitleFontSize(nodeId, v);
        },
        onMemoFontSizeChanged: (v) {
          context.read<MindMapProvider>().updateNodeMemoFontSize(nodeId, v);
        },
        defaultTitleFontSize: provider.defaultTitleFontSize,
        defaultMemoFontSize: provider.defaultMemoFontSize,
        nodeTitleFontSize: node.titleFontSize,
        nodeMemoFontSize: node.memoFontSize,
        onSearch: () {
          _removeOverlay();
          final n = context.read<MindMapProvider>().nodes[nodeId];
          if (n != null) _searchNodeTitle(n.title);
        },
        onCycleAnchor: () {
          context.read<MindMapProvider>().cycleAnchorMode(nodeId);
          _removeOverlay();
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _showActionButtons(nodeId, ctrl);
          });
        },
        onAttach: () {
          _removeOverlay();
          _attachFileToNode(context, context.read<MindMapProvider>(), nodeId);
        },
        onAI: () {
          _removeOverlay();
          _showAIDialog(context, nodeId);
        },
        nodeColor: node.color,
        nodeWidth: node.width,
        nodeHeight: node.height,
        anchorMode: node.anchorMode,
        hasChildren: provider.connections.any((c) => c.fromId == nodeId),
        isCollapsed: node.collapsed,
      ),
    );
    Overlay.of(context).insert(_overlayEntry!);
  }

  void _removeOverlay() {
    if (_overlayEntry != null) {
      _overlayEntry!.remove();
      _overlayEntry = null;
      // オーバーレイを閉じるクリックで範囲選択が解除されないよう抑制
      if (_rangeSelectMode) _suppressNextRangeDeselect = true;
    }
    _connOverlayPendingOnCtrlUp = false;
    if (mounted) setState(() => _actionNodeId = null);
  }

  // ─── 子要素付き削除確認 ──────────────────────────────────────────────────

  void _deleteNodeWithChildCheck(BuildContext ctx, String nodeId) {
    final provider = ctx.read<MindMapProvider>();
    final descendants = provider.getDescendants(nodeId);
    if (descendants.isEmpty) {
      _removeOverlay();
      provider.deleteNode(nodeId);
      return;
    }
    showDialog(
      context: ctx,
      builder: (dctx) => AlertDialog(
        backgroundColor: const Color(0xFF2A2A3E),
        title: const Text('子要素の削除',
            style: TextStyle(color: Colors.white, fontSize: 15)),
        content: Text(
            '${descendants.length}個の子要素が接続されています。\n子要素も一緒に削除しますか？',
            style: const TextStyle(color: Colors.white70, fontSize: 13)),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.pop(dctx);
              _removeOverlay();
              // 親のみ削除
              provider.deleteNode(nodeId);
            },
            child: const Text('親のみ削除',
                style: TextStyle(color: Colors.white54)),
          ),
          ElevatedButton(
            onPressed: () {
              Navigator.pop(dctx);
              _removeOverlay();
              // 子孫も全て削除
              provider.deleteNodes({nodeId, ...descendants});
            },
            style: ElevatedButton.styleFrom(
                backgroundColor: Colors.redAccent),
            child: const Text('全て削除'),
          ),
        ],
      ),
    );
  }

  // ─── 中央表示の基準ノード選択 ──────────────────────────────────────────────

  void _showCenterTargetPicker(BuildContext ctx, MindMapProvider provider) {
    final nodes = provider.nodes.values.toList();
    if (nodes.isEmpty) return;
    showDialog(
      context: ctx,
      builder: (dctx) => AlertDialog(
        backgroundColor: const Color(0xFF2A2A3E),
        title: const Text('中央表示の基準ノード',
            style: TextStyle(color: Colors.white, fontSize: 14)),
        content: SizedBox(
          width: double.maxFinite,
          height: 300,
          child: ListView.builder(
            itemCount: nodes.length + 1,
            itemBuilder: (_, i) {
              if (i == 0) {
                // デフォルト（最初のノード）
                return ListTile(
                  leading: Icon(Icons.auto_awesome,
                      color: _centerTargetNodeId == null
                          ? const Color(0xFF4FC3F7)
                          : Colors.white30,
                      size: 18),
                  title: const Text('デフォルト（最初のノード）',
                      style: TextStyle(color: Colors.white70, fontSize: 13)),
                  selected: _centerTargetNodeId == null,
                  onTap: () {
                    setState(() => _centerTargetNodeId = null);
                    Navigator.pop(dctx);
                    _centerOnRoot();
                  },
                );
              }
              final node = nodes[i - 1];
              final isSelected = _centerTargetNodeId == node.id;
              return ListTile(
                leading: Container(
                  width: 14, height: 14,
                  decoration: BoxDecoration(
                    color: node.color,
                    shape: BoxShape.circle,
                    border: isSelected
                        ? Border.all(color: Colors.white, width: 2)
                        : null,
                  ),
                ),
                title: Text(node.title,
                    style: TextStyle(
                        color: isSelected
                            ? const Color(0xFF4FC3F7)
                            : Colors.white70,
                        fontSize: 13),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis),
                onTap: () {
                  setState(() => _centerTargetNodeId = node.id);
                  Navigator.pop(dctx);
                  _centerOnRoot();
                },
              );
            },
          ),
        ),
      ),
    );
  }

  void _searchNodeTitle(String title) {
    final query = Uri.encodeComponent(title);
    final url = 'https://www.google.com/search?q=$query';
    if (_isDesktop) {
      _showWebDialog(context, url);
      return;
    }
    _openFullscreenVideo(context, url: url);
  }

  // ─── YouTube検索でノード自動生成 ────────────────────────────────────────────

  void _showYoutubeAutoGenDialog(BuildContext ctx, MindMapProvider provider,
      TransformationController ctrl) {
    final keywordCtrl = TextEditingController();
    final countCtrl = TextEditingController(text: '5');
    final minMinCtrl = TextEditingController(text: '0');
    final maxMinCtrl = TextEditingController(text: '');
    showDialog(
      context: ctx,
      builder: (dctx) => StatefulBuilder(
        builder: (sctx, setDialogState) => AlertDialog(
          backgroundColor: const Color(0xFF2A2A3E),
          title: Row(children: [
            Container(
                width: 28, height: 28,
                decoration: const BoxDecoration(
                    color: Color(0xFFE53935), shape: BoxShape.circle),
                child: const Icon(Icons.video_library_rounded,
                    color: Colors.white, size: 16)),
            const SizedBox(width: 10),
            const Expanded(
              child: Text('YouTube動画を自動生成',
                  style: TextStyle(color: Colors.white, fontSize: 14)),
            ),
          ]),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: keywordCtrl,
                    autofocus: true,
                    style: const TextStyle(color: Colors.white, fontSize: 14),
                    decoration: InputDecoration(
                      filled: true,
                      fillColor: Colors.white.withValues(alpha: 0.07),
                      hintText: '検索キーワード',
                      hintStyle:
                          const TextStyle(color: Colors.white38, fontSize: 13),
                      border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide.none),
                      prefixIcon: const Icon(Icons.search,
                          color: Colors.white38, size: 18),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(children: [
                    const Text('件数 ',
                        style: TextStyle(color: Colors.white54, fontSize: 12)),
                    const SizedBox(width: 4),
                    SizedBox(
                      width: 50,
                      child: TextField(
                        controller: countCtrl,
                        keyboardType: TextInputType.number,
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.white, fontSize: 13),
                        decoration: InputDecoration(
                          filled: true,
                          fillColor: Colors.white.withValues(alpha: 0.07),
                          contentPadding: const EdgeInsets.symmetric(
                              vertical: 6, horizontal: 8),
                          border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(8),
                              borderSide: BorderSide.none),
                        ),
                      ),
                    ),
                  ]),
                  const SizedBox(height: 10),
                  Row(children: [
                    const Text('長さ ',
                        style: TextStyle(color: Colors.white54, fontSize: 12)),
                    const SizedBox(width: 4),
                    SizedBox(
                      width: 44,
                      child: TextField(
                        controller: minMinCtrl,
                        keyboardType: TextInputType.number,
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.white, fontSize: 13),
                        decoration: InputDecoration(
                          filled: true,
                          fillColor: Colors.white.withValues(alpha: 0.07),
                          contentPadding: const EdgeInsets.symmetric(
                              vertical: 6, horizontal: 6),
                          border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(8),
                              borderSide: BorderSide.none),
                          hintText: '0',
                          hintStyle: const TextStyle(
                              color: Colors.white24, fontSize: 12),
                        ),
                      ),
                    ),
                    const Text(' 〜 ',
                        style: TextStyle(color: Colors.white38, fontSize: 12)),
                    SizedBox(
                      width: 44,
                      child: TextField(
                        controller: maxMinCtrl,
                        keyboardType: TextInputType.number,
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.white, fontSize: 13),
                        decoration: InputDecoration(
                          filled: true,
                          fillColor: Colors.white.withValues(alpha: 0.07),
                          contentPadding: const EdgeInsets.symmetric(
                              vertical: 6, horizontal: 6),
                          border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(8),
                              borderSide: BorderSide.none),
                          hintText: '∞',
                          hintStyle: const TextStyle(
                              color: Colors.white24, fontSize: 12),
                        ),
                      ),
                    ),
                    const Text(' 分',
                        style: TextStyle(color: Colors.white54, fontSize: 12)),
                  ]),
                  // 生成済み動画の履歴
                  if (provider.generatedVideoCount > 0) ...[
                    const SizedBox(height: 14),
                    Row(children: [
                      Icon(Icons.history_rounded,
                          color: Colors.white.withValues(alpha: 0.3), size: 14),
                      const SizedBox(width: 4),
                      Text(
                          '生成済み: ${provider.generatedVideoCount}件',
                          style: TextStyle(
                              color: Colors.white.withValues(alpha: 0.4),
                              fontSize: 11)),
                      const Spacer(),
                      GestureDetector(
                        onTap: () {
                          provider.clearGeneratedVideoIds();
                          setDialogState(() {});
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: Colors.red.withValues(alpha: 0.15),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: const Text('履歴クリア',
                              style: TextStyle(
                                  color: Colors.redAccent,
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600)),
                        ),
                      ),
                    ]),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(dctx),
                child: const Text('キャンセル',
                    style: TextStyle(color: Colors.white54))),
            ElevatedButton(
              onPressed: () {
                final kw = keywordCtrl.text.trim();
                if (kw.isEmpty) return;
                final count = int.tryParse(countCtrl.text.trim()) ?? 5;
                final minMin = int.tryParse(minMinCtrl.text.trim()) ?? 0;
                final maxMin = int.tryParse(maxMinCtrl.text.trim()) ?? 0;
                Navigator.pop(dctx);
                _executeYoutubeSearch(
                    kw, count.clamp(1, 30), minMin, maxMin, provider, ctrl);
              },
              style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFFE53935)),
              child: const Text('生成'),
            ),
          ],
        ),
      ),
    );
  }

  void _executeYoutubeSearch(String keyword, int count,
      int minMinutes, int maxMinutes,
      MindMapProvider provider, TransformationController ctrl) {
    // PC版はデスクトップYouTube、モバイル版はモバイルYouTube
    final searchUrl = _isDesktop
        ? 'https://www.youtube.com/results?search_query=${Uri.encodeComponent(keyword)}'
        : 'https://m.youtube.com/results?search_query=${Uri.encodeComponent(keyword)}';

    // basePos をここで事前計算（シートを開く前に確定させる）
    final s = View.of(context).physicalSize / View.of(context).devicePixelRatio;
    final center = _globalToCanvas(Offset(s.width / 2, s.height / 2), ctrl);
    final preBasePos = center - const Offset(100, 50);

    void onResults(List<String> videoIds, List<String> titles) {
      if (!mounted) return;
      final basePos = preBasePos;
      final result = provider.addYoutubeNodes(
          keyword, videoIds, titles, basePos,
          startIndex: 0, batchSize: 10);
      final parentId = result.$1;
      final remaining = result.$2;
      // ノード生成後、親ノードを中央に表示
      if (parentId.isNotEmpty && mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          final parentNode = provider.nodes[parentId];
          if (parentNode != null) {
            ctrl.value = _matrixFor(parentNode.position, _kDefaultScale);
            _lastMatrix = ctrl.value.clone();
          }
        });
      }
      if (remaining > 0 && parentId.isNotEmpty && mounted) {
        _showLoadMoreSnackBar(
            keyword, videoIds, titles, basePos, 10, parentId, provider);
      }
    }

    final sheet = _YoutubeSearchSheet(
      keyword: keyword,
      count: count,
      minMinutes: minMinutes,
      maxMinutes: maxMinutes,
      searchUrl: searchUrl,
      onResults: onResults,
    );

    if (_isDesktop) {
      showDialog(
        context: context,
        barrierColor: Colors.black.withValues(alpha: 0.75),
        builder: (_) => Dialog(
          backgroundColor: Colors.transparent,
          insetPadding: const EdgeInsets.symmetric(horizontal: 60, vertical: 40),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: SizedBox(
              width: 800, height: 550,
              child: _WindowsYoutubeSearchSheet(
                keyword: keyword,
                count: count,
                minMinutes: minMinutes,
                maxMinutes: maxMinutes,
                searchUrl: searchUrl,
                onResults: onResults,
              ),
            ),
          ),
        ),
      );
    } else {
      showModalBottomSheet(
        context: context,
        isScrollControlled: true,
        backgroundColor: Colors.black,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        builder: (_) => sheet,
      );
    }
  }

  /// 「続きを出力」スナックバーを表示
  void _showLoadMoreSnackBar(String keyword, List<String> videoIds,
      List<String> titles, Offset basePos, int nextStart, String parentId,
      MindMapProvider provider) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 10),
        backgroundColor: const Color(0xFF2A2A3E),
        content: Text('残り ${videoIds.length - nextStart} 件の動画があります',
            style: const TextStyle(color: Colors.white70, fontSize: 13)),
        action: SnackBarAction(
          label: '続きを出力',
          textColor: const Color(0xFFE53935),
          onPressed: () {
            final result = provider.addYoutubeNodes(
                keyword, videoIds, titles, basePos,
                startIndex: nextStart, batchSize: 10,
                existingParentId: parentId);
            final newParentId = result.$1;
            final remaining = result.$2;
            if (remaining > 0 && newParentId.isNotEmpty && mounted) {
              _showLoadMoreSnackBar(keyword, videoIds, titles, basePos,
                  nextStart + 10, newParentId, provider);
            }
          },
        ),
      ),
    );
  }

  // ─── YouTube動画タイトル自動取得 ──────────────────────────────────────────

  void _fetchYoutubeTitle(
      String videoId, String nodeId, MindMapProvider provider,
      {bool force = false}) {
    // force=false の場合のみ既存タイトルをチェック
    if (!force) {
      final existingNode = provider.nodes[nodeId];
      if (existingNode != null && existingNode.title.trim().isNotEmpty) {
        return;
      }
    }
    // ── まず YouTube oEmbed API を試す（高速・確実） ──
    // https://www.youtube.com/oembed?url=...&format=json
    // 失敗時は WebView フォールバックに切り替え
    _fetchYoutubeTitleViaOEmbed(videoId, nodeId, provider, force: force)
        .catchError((_) {
      if (mounted) {
        _fetchYoutubeTitleViaWebView(videoId, nodeId, provider, force: force);
      }
    });
  }

  Future<void> _fetchYoutubeTitleViaOEmbed(
      String videoId, String nodeId, MindMapProvider provider,
      {required bool force}) async {
    final url = Uri.parse(
        'https://www.youtube.com/oembed?url=https://www.youtube.com/watch?v=$videoId&format=json');
    final client = HttpClient();
    try {
      client.connectionTimeout = const Duration(seconds: 8);
      final req = await client.getUrl(url);
      final resp = await req.close().timeout(const Duration(seconds: 8));
      if (resp.statusCode != 200) {
        throw Exception('oembed status ${resp.statusCode}');
      }
      final body = await resp.transform(utf8.decoder).join();
      final data = jsonDecode(body) as Map<String, dynamic>;
      final title = (data['title'] as String?)?.trim() ?? '';
      if (title.isEmpty) throw Exception('empty title');
      if (!mounted) return;
      if (force) {
        provider.updateNodeTitle(nodeId, title);
      } else {
        final n = provider.nodes[nodeId];
        if (n != null && n.title.trim().isEmpty) {
          provider.updateNodeTitle(nodeId, title);
        }
      }
    } finally {
      client.close(force: true);
    }
  }

  /// 全ノードを走査し、YouTube動画ノードでタイトルが空 or "Video N" 形式のものを
  /// oEmbed API で補完する。並列5件・各ノード成功で即更新。
  Future<void> _backfillMissingTitlesViaOEmbed(MindMapProvider provider) async {
    final targets = <(String nodeId, String videoId)>[];
    final ridRe = RegExp(r'^Video \d+$');
    for (final n in provider.nodes.values) {
      final yt = n.youtubeUrl ?? '';
      if (yt.isEmpty) continue;
      final m = RegExp(r'[?&]v=([a-zA-Z0-9_-]{11})').firstMatch(yt) ??
          RegExp(r'/shorts/([a-zA-Z0-9_-]{11})').firstMatch(yt);
      if (m == null) continue;
      final t = n.title.trim();
      if (t.isEmpty || ridRe.hasMatch(t)) {
        targets.add((n.id, m.group(1)!));
      }
    }
    if (targets.isEmpty) return;

    // 並列度5でフェッチ
    int idx = 0;
    Future<void> worker() async {
      while (idx < targets.length && mounted) {
        final i = idx++;
        final (nodeId, vid) = targets[i];
        try {
          await _fetchYoutubeTitleViaOEmbed(vid, nodeId, provider, force: true);
        } catch (_) { /* ignore */ }
      }
    }
    await Future.wait(List.generate(5, (_) => worker()));
  }

  void _fetchYoutubeTitleViaWebView(
      String videoId, String nodeId, MindMapProvider provider,
      {required bool force}) {
    if (_isDesktop) {
      _fetchYoutubeTitleWindows(videoId, nodeId, provider, force: force);
      return;
    }
    // モバイル WebView フォールバック: 複数回ポーリング + og:title 優先
    late final WebViewController wvc;
    bool sent = false;
    wvc = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0x00000000))
      ..setUserAgent(
          'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 Chrome/120.0.0.0 Mobile Safari/537.36')
      ..addJavaScriptChannel('FlutterTitle',
          onMessageReceived: (msg) {
        if (sent) return;
        final title = msg.message.trim();
        if (title.isEmpty || title == 'YouTube') return;
        sent = true;
        if (mounted) {
          if (force) {
            provider.updateNodeTitle(nodeId, title);
          } else {
            final n = provider.nodes[nodeId];
            if (n != null && n.title.trim().isEmpty) {
              provider.updateNodeTitle(nodeId, title);
            }
          }
        }
      })
      ..setNavigationDelegate(NavigationDelegate(
        onPageFinished: (_) {
          // 500ms 〜 6000ms まで複数回ポーリング
          for (final delay in [500, 1500, 3000, 5000, 8000]) {
            Future.delayed(Duration(milliseconds: delay), () {
              wvc.runJavaScript('''
                (function() {
                  try {
                    // og:title メタタグを優先
                    var meta = document.querySelector('meta[property="og:title"]');
                    var t = meta ? (meta.getAttribute('content') || '') : '';
                    if (!t) {
                      t = document.title || '';
                      t = t.replace(/\\s*-\\s*YouTube\\s*\$/, '').trim();
                    }
                    if (t && t !== 'YouTube') FlutterTitle.postMessage(t);
                  } catch(e) {}
                })();
              ''');
            });
          }
        },
      ))
      ..loadRequest(Uri.parse(
          'https://m.youtube.com/watch?v=$videoId'));
  }

  Future<void> _fetchYoutubeTitleWindows(
      String videoId, String nodeId, MindMapProvider provider,
      {bool force = false}) async {
    final ctrl = wv_win.WebviewController();
    try {
      await ctrl.initialize();
      ctrl.title.listen((t) {
        if (t != null && t.isNotEmpty && t != 'YouTube' && mounted) {
          // " - YouTube" を除去
          final clean = t.replaceAll(RegExp(r'\s*-\s*YouTube\s*$'), '').trim();
          if (clean.isNotEmpty) {
            if (force) {
              provider.updateNodeTitle(nodeId, clean);
            } else {
              final n = provider.nodes[nodeId];
              if (n != null && n.title.trim().isEmpty) {
                provider.updateNodeTitle(nodeId, clean);
              }
            }
          }
        }
      });
      ctrl.loadingState.listen((state) async {
        if (state == wv_win.LoadingState.navigationCompleted) {
          await Future.delayed(const Duration(seconds: 2));
          try {
            await ctrl.executeScript('''
              (function() {
                try {
                  var t = document.title || '';
                  t = t.replace(/ - YouTube\$/, '').trim();
                  document.title = t;
                } catch(e) {}
              })();
            ''');
          } catch (_) {}
          // タイトル取得後にdisposeするため少し待つ
          await Future.delayed(const Duration(seconds: 1));
          ctrl.dispose();
        }
      });
      await ctrl.loadUrl('https://www.youtube.com/watch?v=$videoId');
    } catch (_) {
      try { ctrl.dispose(); } catch (_) {}
    }
  }

  // ─── YouTubeプレイリスト展開 ────────────────────────────────────────────────

  String? _extractPlaylistId(String url) {
    final m = RegExp(r'[?&]list=([a-zA-Z0-9_-]+)').firstMatch(url);
    return m?.group(1);
  }

  /// YouTubeチャンネルURLを検出し、(キー, 動画一覧URL) を返す。
  /// 検出できなければ null。
  ///
  /// 対応URL形式:
  /// - https://www.youtube.com/@handle
  /// - https://www.youtube.com/channel/UCxxxxxxxx
  /// - https://www.youtube.com/c/customname
  /// - https://www.youtube.com/user/username
  /// - 上記の末尾に /videos, /featured, /streams 等があってもOK
  (String key, String videosUrl)? _extractChannelInfo(String url) {
    // @handle 形式
    final mHandle = RegExp(r'youtube\.com/(@[A-Za-z0-9._-]+)').firstMatch(url);
    if (mHandle != null) {
      final handle = mHandle.group(1)!;
      return ('channel:$handle', 'https://m.youtube.com/$handle/videos');
    }
    // /channel/UCxxxx 形式
    final mChannel = RegExp(r'youtube\.com/channel/([A-Za-z0-9_-]+)').firstMatch(url);
    if (mChannel != null) {
      final cid = mChannel.group(1)!;
      return ('channel:$cid', 'https://m.youtube.com/channel/$cid/videos');
    }
    // /c/customname 形式
    final mC = RegExp(r'youtube\.com/c/([A-Za-z0-9._-]+)').firstMatch(url);
    if (mC != null) {
      final name = mC.group(1)!;
      return ('channel:c/$name', 'https://m.youtube.com/c/$name/videos');
    }
    // /user/username 形式
    final mUser = RegExp(r'youtube\.com/user/([A-Za-z0-9._-]+)').firstMatch(url);
    if (mUser != null) {
      final name = mUser.group(1)!;
      return ('channel:user/$name', 'https://m.youtube.com/user/$name/videos');
    }
    return null;
  }

  /// チャンネル展開モードを選択するダイアログを表示。
  /// 'videos' / 'shorts' / 'both' / null(キャンセル) を返す。
  /// フィルターや自動削除設定もこのダイアログ内で行う。
  Future<String?> _pickChannelMode() async {
    final provider = context.read<MindMapProvider>();
    return showDialog<String>(
      context: context,
      builder: (dctx) => _ChannelSettingsDialog(provider: provider),
    );
  }

  void _loadPlaylistVideos(
      String playlistId, MindMapNode parentNode, MindMapProvider provider,
      {String? customUrl, bool isChannel = false, String? channelMode}) {
    // 読み込むURLリストを作る
    // - プレイリスト: 1つだけ
    // - チャンネル: channelMode に応じて /videos と /shorts を組み立て
    final List<String> urls = [];
    if (customUrl != null) {
      // /videos で終わっていなければ追加
      final base = customUrl.replaceAll(RegExp(r'/videos$'), '');
      final mode = channelMode ?? 'videos';
      if (isChannel) {
        if (mode == 'videos' || mode == 'both') urls.add('$base/videos');
        if (mode == 'shorts' || mode == 'both') urls.add('$base/shorts');
      } else {
        urls.add(customUrl);
      }
    } else {
      urls.add('https://m.youtube.com/playlist?list=$playlistId');
    }
    if (urls.isEmpty) return;

    void onResults(List<String> videoIds, List<String> titles, String? pageTitle, List<int> viewCounts) {
        // チャンネル名が取得できて、親ノードのタイトルが空ならチャンネル名をセット
        if (isChannel && pageTitle != null && pageTitle.isNotEmpty) {
          final current = provider.nodes[parentNode.id];
          if (current != null && current.title.trim().isEmpty) {
            provider.updateNodeTitle(parentNode.id, pageTitle);
          }
        }

        // フィルターを適用
        List<String> filteredIds = videoIds;
        List<String> filteredTitles = titles;
        if (isChannel) {
          final filtered = provider.filterChannelVideos(videoIds, titles,
              viewCounts: viewCounts.isNotEmpty ? viewCounts : null);
          filteredIds = filtered.$1;
          filteredTitles = filtered.$2;
        }

        // チャンネル動画キューを登録（自動補充用）
        if (isChannel) {
          provider.registerChannelQueue(
              parentNode.id, filteredIds, filteredTitles);
        }

        // 自動削除モードONなら最初のN件だけ表示
        int batchSize = 5;
        if (isChannel && provider.autoDeleteWatched) {
          batchSize = provider.unwatchedLimit;
        }

        final basePos = Offset(
            parentNode.position.dx + 200, parentNode.position.dy);
        final result = provider.addPlaylistNodes(
          playlistId,
          filteredIds,
          filteredTitles,
          basePos,
          parentNodeId: parentNode.id,
          startIndex: 0,
          batchSize: batchSize,
        );
        final pId = result.$1;
        final remaining = result.$2;
        final loadMoreId = result.$3;
        final nextStart = result.$4;
        if (remaining > 0 && loadMoreId != null) {
          _playlistLoadMoreInfo[loadMoreId] = _PlaylistLoadMoreData(
            playlistId: playlistId,
            videoIds: filteredIds,
            titles: filteredTitles,
            basePos: basePos,
            nextStart: nextStart,
            parentId: pId,
          );
        }

        // 抽出時にタイトルが取れなかった動画について oEmbed で補完
        // （DOMからの取得は非ログイン状態だと失敗することがある）
        _backfillMissingTitlesViaOEmbed(provider);
    }

    final sheet = _PlaylistExtractSheet(
      urls: urls,
      playlistId: playlistId,
      extractPageTitle: isChannel,
      onResults: onResults,
    );

    if (_isDesktop) {
      showDialog(
        context: context,
        barrierColor: Colors.black.withValues(alpha: 0.75),
        builder: (_) => Dialog(
          backgroundColor: Colors.transparent,
          insetPadding: const EdgeInsets.symmetric(horizontal: 60, vertical: 40),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: SizedBox(
              width: 800, height: 550,
              child: _WindowsPlaylistExtractSheet(
                urls: urls,
                playlistId: playlistId,
                extractPageTitle: isChannel,
                onResults: onResults,
              ),
            ),
          ),
        ),
      );
    } else {
      showModalBottomSheet(
        context: context,
        isScrollControlled: true,
        backgroundColor: Colors.black,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        builder: (_) => sheet,
      );
    }
  }

  /// 「続きを出す」ノードがタップされた時の処理
  void _handleLoadMoreNodeTap(String nodeId, MindMapProvider provider) {
    final data = _playlistLoadMoreInfo[nodeId];
    if (data == null) return;

    provider.deleteNode(nodeId);
    _playlistLoadMoreInfo.remove(nodeId);

    final result = provider.addPlaylistNodes(
      data.playlistId,
      data.videoIds,
      data.titles,
      data.basePos,
      parentNodeId: data.parentId,
      startIndex: data.nextStart,
      batchSize: 5,
    );
    final newParentId = result.$1;
    final newRemaining = result.$2;
    final newLoadMoreId = result.$3;
    final newNextStart = result.$4;

    if (newRemaining > 0 && newLoadMoreId != null) {
      _playlistLoadMoreInfo[newLoadMoreId] = _PlaylistLoadMoreData(
        playlistId: data.playlistId,
        videoIds: data.videoIds,
        titles: data.titles,
        basePos: data.basePos,
        nextStart: newNextStart,
        parentId: newParentId,
      );
    }
  }

  void _resetInteractionState() {
    _stopEdgeScroll();
    _removeOverlay();
    _movingPointerId = null;
    _moveDragAnchor = null;
    if (mounted) {
      setState(() {
        _moveModeNodeId = null;
        _movingPos = null;
        _currentSnap = null;
        _selectedConnections.clear();
        _rangeStart = null;
        _rangeEnd = null;
        _rangeDragging = false;
        _rangeDragAnchor = null;
        _rangeDragDelta = Offset.zero;
        _siblingGuideParentId = null;
        _siblingGuidePos = null;
        _canvasLongPressActive = false;
        _canvasLongPressStart = null;
      });
    }
  }

  // ─── リンクを開く ──────────────────────────────────────────────────────────

  void _openNodeLink(MindMapNode node) {
    final url = _nodeGetLink(node);
    final videoId = NodeWidget.extractVideoId(url);
    final isMp4 = videoId == null && NodeWidget.isMp4Url(url);
    if (videoId != null) {
      // 同じ親の兄弟YouTube動画をプレイリストとして構築
      final provider = context.read<MindMapProvider>();
      final conns = provider.connections;
      // この node の親を探す
      String? parentId;
      for (final c in conns) {
        if (c.toId == node.id) { parentId = c.fromId; break; }
      }
      final playlist = <String>[];
      int startIdx = 0;
      if (parentId != null) {
        // 親の子ノードでYouTube URLを持つものを順番に
        for (final c in conns) {
          if (c.fromId == parentId) {
            final child = provider.nodes[c.toId];
            if (child != null && (child.youtubeUrl ?? '').isNotEmpty) {
              final vid = NodeWidget.extractVideoId(child.youtubeUrl!);
              if (vid != null) {
                playlist.add('https://www.youtube.com/watch?v=$vid');
              }
            }
          }
        }
        // このノードのインデックスを探す
        final thisUrl = 'https://www.youtube.com/watch?v=$videoId';
        startIdx = playlist.indexOf(thisUrl).clamp(0, playlist.length - 1);
      }
      if (playlist.isEmpty) {
        playlist.add('https://www.youtube.com/watch?v=$videoId');
      }

      // 最後に見た動画を記録
      provider.saveVideoPosition(videoId, provider.getVideoPosition(videoId));

      // 自動削除モードON → プレーヤーを閉じた後に視聴完了ノードを削除して補充
      final parentIdForDelete = parentId;
      final shouldAutoDelete = provider.autoDeleteWatched;

      if (_isDesktop) {
        _showWebDialog(context, playlist[startIdx],
            playlist: playlist, startIndex: startIdx).then((_) {
          if (shouldAutoDelete) {
            provider.processWatchedAndRefill(parentIdForDelete);
          }
        });
      } else {
        _openFullscreenVideo(context,
            url: playlist[startIdx],
            playlist: playlist,
            startIndex: startIdx).then((_) {
          if (shouldAutoDelete) {
            provider.processWatchedAndRefill(parentIdForDelete);
          }
        });
      }
    } else if (isMp4) {
      if (_isDesktop) {
        _showWebDialog(context, url);
      } else {
        _openFullscreenVideo(context, url: url);
      }
    } else {
      _launchUrl(url);
    }
  }

  void _openLink(String url) {
    final videoId = NodeWidget.extractVideoId(url);
    final isMp4 = videoId == null && NodeWidget.isMp4Url(url);
    if (videoId != null) {
      final ytUrl = 'https://www.youtube.com/watch?v=$videoId';
      if (_isDesktop) {
        _showWebDialog(context, ytUrl);
      } else {
        _openFullscreenVideo(context, url: ytUrl);
      }
    } else if (isMp4) {
      if (_isDesktop) {
        _showWebDialog(context, url);
      } else {
        _openFullscreenVideo(context, url: url);
      }
    } else {
      _launchUrl(url);
    }
  }

  /// モバイル：動画/Webを全画面で開く
  Future<void> _openFullscreenVideo(BuildContext ctx, {
    required String url,
    List<String> playlist = const [],
    int startIndex = 0,
  }) {
    return Navigator.of(ctx).push(MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => _FullscreenVideoPage(
        url: url,
        playlist: playlist,
        startIndex: startIndex,
      ),
    ));
  }

  Future<void> _launchUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('URLを開けません: $url')),
        );
      }
    }
  }

  // ─── 接続線タップ ────────────────────────────────────────────────────────

  void _onConnectionTap(
      Offset globalPos, TransformationController ctrl, MindMapProvider provider) {
    final canvasPos = _globalToCanvas(globalPos, ctrl);
    final painter = ConnectionPainter(
      nodes: Map.of(provider.nodes),
      connections: List.of(provider.connections),
    );
    final hit = painter.findConnection(canvasPos);
    if (hit == null) {
      // 接続なし → 接続が選択されていれば解除する
      if (_selectedConnections.isNotEmpty) {
        _resetInteractionState();
      }
      return;
    }
    final isCtrl = HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;
    if (isCtrl) {
      // Ctrl+クリック: トグル追加/削除（オーバーレイは出さず、Ctrlリリース時に表示）
      setState(() {
        if (_selectedConnections.contains(hit)) {
          _selectedConnections.remove(hit);
        } else {
          _selectedConnections.add(hit);
        }
        _lastCtrlConnectionTapPos = globalPos;
        _connOverlayPendingOnCtrlUp = _selectedConnections.isNotEmpty;
      });
    } else if (_selectedConnections.length > 1 &&
        _selectedConnections.contains(hit)) {
      // 複数選択中で、選択中の接続をクリック → 選択を維持してメニュー表示
      _showConnectionDeleteOverlay(hit, globalPos, provider);
    } else {
      // 通常クリック: 単一選択 + メニュー表示
      setState(() {
        _selectedConnections.clear();
        _selectedConnections.add(hit);
        _lastCtrlConnectionTapPos = null;
        _connOverlayPendingOnCtrlUp = false;
      });
      _showConnectionDeleteOverlay(hit, globalPos, provider);
    }
  }

  /// 選択中の接続に対してメニューを表示（右クリック or 再タップ用）
  void _showConnectionMenu(Offset globalPos, MindMapProvider provider) {
    if (_selectedConnections.isEmpty) return;
    _showConnectionDeleteOverlay(
        _selectedConnections.first, globalPos, provider);
  }

  // ─── PC版：キャンバス右クリックメニュー ─────────────────────────────────

  void _showCanvasContextMenu(Offset globalPos, TransformationController ctrl,
      MindMapProvider provider) {
    _removeOverlay();
    final mq = MediaQuery.of(context);
    final sw = mq.size.width;
    final sh = mq.size.height;

    // メニュー項目を構築
    final List<Widget> items = [
      _CtxMenuItem(
        icon: Icons.add_circle_rounded,
        label: 'ノードを追加',
        color: const Color(0xFF6C63FF),
        onTap: () {
          _removeOverlay();
          final canvasPos = _globalToCanvas(globalPos, ctrl);
          provider.addNodeAtCenter(canvasPos - const Offset(80, 21));
        },
      ),
      _CtxMenuItem(
        icon: Icons.link_rounded,
        label: 'リンクを挿入',
        color: const Color(0xFF4FC3F7),
        onTap: () {
          _removeOverlay();
          _addLinkNodeFromCanvas(context, provider, ctrl, globalPos);
        },
      ),
      _CtxMenuItem(
        icon: Icons.attach_file_rounded,
        label: 'ファイルを添付',
        color: const Color(0xFFFF6B6B),
        onTap: () {
          _removeOverlay();
          _pickAndAttachFile(context, provider, ctrl);
        },
      ),
      _CtxMenuItem(
        icon: Icons.select_all_rounded,
        label: '範囲選択',
        color: const Color(0xFF4FC3F7),
        onTap: () {
          _removeOverlay();
          setState(() {
            _rangeSelectMode = true;
            _rangeSelectedIds.clear();
          });
        },
      ),
      if (_rangeSelectedIds.isNotEmpty) ...[
        _CtxMenuItem(
          icon: Icons.content_copy_rounded,
          label: 'コピー  Ctrl+C',
          color: const Color(0xFF4FC3F7),
          onTap: () {
            _removeOverlay();
            _handleCopy(provider);
          },
        ),
        _CtxMenuItem(
          icon: Icons.delete_rounded,
          label: '選択を削除  Del',
          color: Colors.redAccent,
          onTap: () {
            _removeOverlay();
            _confirmDeleteSelected(context, provider);
          },
        ),
      ],
      if (provider.namedGroups.isNotEmpty)
        _CtxMenuItem(
          icon: Icons.bookmarks_rounded,
          label: 'グループ一覧',
          color: const Color(0xFFFFB347),
          onTap: () {
            _removeOverlay();
            _showGroupListDialog(context, provider);
          },
        ),
      const Divider(color: Colors.white10, height: 1),
      _CtxMenuToggle(
        icon: Icons.swap_horiz_rounded,
        label: '左右移動を固定',
        color: const Color(0xFF4FC3F7),
        checked: _lockH,
        onTap: () {
          setState(() => _lockH = !_lockH);
          _removeOverlay();
        },
      ),
      _CtxMenuToggle(
        icon: Icons.swap_vert_rounded,
        label: '上下移動を固定',
        color: const Color(0xFF4FC3F7),
        checked: _lockV,
        onTap: () {
          setState(() => _lockV = !_lockV);
          _removeOverlay();
        },
      ),
      const Divider(color: Colors.white10, height: 1),
      _CtxMenuItem(
        icon: Icons.my_location_rounded,
        label: '基準位置へ移動',
        color: Colors.white54,
        onTap: () {
          _removeOverlay();
          _centerOnRoot();
        },
      ),
      _CtxMenuItem(
        icon: Icons.add_location_alt_rounded,
        label: '基準位置を設定',
        color: const Color(0xFF43B97F),
        onTap: () {
          _removeOverlay();
          setState(() => _settingRefMode = true);
        },
      ),
      _CtxMenuItem(
        icon: Icons.auto_fix_high_rounded,
        label: 'ノードを整列',
        color: const Color(0xFFBA68C8),
        onTap: () {
          _removeOverlay();
          provider.autoLayoutTree();
          _centerOnRoot();
        },
      ),
      const Divider(color: Colors.white10, height: 1),
      _CtxMenuItem(
        icon: Icons.text_fields_rounded,
        label: '文字サイズ設定',
        color: const Color(0xFFFFB347),
        onTap: () {
          _removeOverlay();
          _showGlobalFontSizeDialog(context, provider);
        },
      ),
    ];

    // 各項目の推定高さ (MenuItem=46, Toggle=44, Divider=1)
    double estH = 0;
    for (final w in items) {
      if (w is Divider) {
        estH += 1;
      } else if (w is _CtxMenuToggle) {
        estH += 44;
      } else {
        estH += 46;
      }
    }
    final maxAvail = sh - mq.padding.top - mq.padding.bottom - 32;
    final useTwoCol = estH > maxAvail;

    final double menuW = useTwoCol ? 420.0 : 210.0;
    double left = globalPos.dx.clamp(8.0, sw - menuW - 8.0);
    double top = globalPos.dy.clamp(
        mq.padding.top + 8, sh - (useTwoCol ? estH / 2 + 16 : estH + 16).clamp(100.0, maxAvail));

    _overlayEntry = OverlayEntry(
      builder: (_) => Stack(children: [
        Positioned.fill(
          child: GestureDetector(
            onTap: _removeOverlay,
            onSecondaryTap: _removeOverlay,
            behavior: HitTestBehavior.translucent,
            child: const SizedBox.expand(),
          ),
        ),
        Positioned(
          left: left,
          top: top,
          child: Material(
            color: Colors.transparent,
            child: Container(
              width: menuW,
              constraints: BoxConstraints(maxHeight: maxAvail),
              decoration: BoxDecoration(
                color: const Color(0xFF1E1E32),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.6),
                    blurRadius: 20,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: useTwoCol
                  ? SingleChildScrollView(
                      child: _buildTwoColMenu(items),
                    )
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      children: items,
                    ),
            ),
          ),
        ),
      ]),
    );
    Overlay.of(context).insert(_overlayEntry!);
  }

  // ─── PC版：ノード右クリックメニュー ─────────────────────────────────────

  void _showNodeContextMenu(String nodeId, Offset globalPos,
      TransformationController ctrl) {
    _removeOverlay();
    setState(() => _actionNodeId = nodeId);

    final provider = context.read<MindMapProvider>();
    final node = provider.nodes[nodeId];
    if (node == null) return;

    final mq = MediaQuery.of(context);
    final sw = mq.size.width;
    final sh = mq.size.height;

    // メニュー項目を構築
    final List<Widget> items = [
      _CtxMenuItem(
        icon: Icons.edit_rounded,
        label: '編集',
        color: const Color(0xFF4FC3F7),
        onTap: () {
          _removeOverlay();
          final n = provider.nodes[nodeId];
          if (n != null) _startInlineTitleEdit(context, n);
        },
      ),
      _CtxMenuItem(
        icon: Icons.link_rounded,
        label: 'リンク',
        color: const Color(0xFFFFB347),
        onTap: () {
          _removeOverlay();
          final n = provider.nodes[nodeId];
          if (n != null) _editLink(context, n);
        },
      ),
      _CtxMenuItem(
        icon: Icons.attach_file_rounded,
        label: '添付ファイル',
        color: const Color(0xFFFF6B6B),
        onTap: () {
          _removeOverlay();
          _attachFileToNode(context, provider, nodeId);
        },
      ),
      _CtxMenuItem(
        icon: Icons.search_rounded,
        label: '検索',
        color: const Color(0xFF90CAF9),
        onTap: () {
          _removeOverlay();
          final n = provider.nodes[nodeId];
          if (n != null) _searchNodeTitle(n.title);
        },
      ),
      if (provider.connections.any((c) => c.fromId == nodeId))
        _CtxMenuItem(
          icon: node.collapsed
              ? Icons.unfold_more_rounded
              : Icons.unfold_less_rounded,
          label: node.collapsed ? '展開' : '格納',
          color: const Color(0xFF7E57C2),
          onTap: () {
            _removeOverlay();
            provider.toggleNodeCollapsed(nodeId);
          },
        ),
      const Divider(color: Colors.white10, height: 1),
      // カラー選択行
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: _ActionOverlayState._colors.map((c) {
            final on = c.value == node.color.value;
            return GestureDetector(
              onTap: () {
                provider.updateNodeColor(nodeId, c);
              },
              child: Container(
                width: 20,
                height: 20,
                margin: const EdgeInsets.symmetric(horizontal: 2),
                decoration: BoxDecoration(
                  color: c,
                  shape: BoxShape.circle,
                  border: on
                      ? Border.all(color: Colors.white, width: 2.5)
                      : Border.all(
                          color: Colors.white.withValues(alpha: 0.2),
                          width: 1),
                ),
              ),
            );
          }).toList(),
        ),
      ),
      const Divider(color: Colors.white10, height: 1),
      _CtxMenuItem(
        icon: Icons.delete_rounded,
        label: '削除',
        color: Colors.red.shade400,
        onTap: () {
          _removeOverlay();
          _deleteNodeWithChildCheck(context, nodeId);
        },
      ),
      const Divider(color: Colors.white10, height: 1),
      // 文字サイズリアルタイム調整
      _CtxFontSizeRow(
        nodeId: nodeId,
        node: node,
        provider: provider,
        defaultTitleFontSize: provider.defaultTitleFontSize,
        defaultMemoFontSize: provider.defaultMemoFontSize,
      ),
    ];

    // 推定高さ
    double estH = 0;
    for (final w in items) {
      if (w is Divider) {
        estH += 1;
      } else if (w is _CtxFontSizeRow) {
        estH += 90;
      } else if (w is Padding) {
        estH += 36;
      } else {
        estH += 46;
      }
    }
    final maxAvail = sh - mq.padding.top - mq.padding.bottom - 32;
    final useTwoCol = estH > maxAvail;

    final double menuW = useTwoCol ? 410.0 : 200.0;
    double left = globalPos.dx.clamp(8.0, sw - menuW - 8.0);
    double top = globalPos.dy.clamp(mq.padding.top + 8,
        sh - (useTwoCol ? estH / 2 + 16 : estH + 16).clamp(100.0, maxAvail));

    _overlayEntry = OverlayEntry(
      builder: (_) => Stack(children: [
        Positioned.fill(
          child: GestureDetector(
            onTap: _removeOverlay,
            onSecondaryTap: _removeOverlay,
            behavior: HitTestBehavior.translucent,
            child: const SizedBox.expand(),
          ),
        ),
        Positioned(
          left: left,
          top: top,
          child: Material(
            color: Colors.transparent,
            child: Container(
              width: menuW,
              constraints: BoxConstraints(maxHeight: maxAvail),
              decoration: BoxDecoration(
                color: const Color(0xFF1E1E32),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.6),
                    blurRadius: 20,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: useTwoCol
                  ? SingleChildScrollView(
                      child: _buildTwoColMenu(items),
                    )
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      children: items,
                    ),
            ),
          ),
        ),
      ]),
    );
    Overlay.of(context).insert(_overlayEntry!);
  }

  /// メニュー項目を2列に分割して表示
  Widget _buildTwoColMenu(List<Widget> items) {
    // Divider以外の実項目を抽出
    final actionItems = <Widget>[];
    final fullWidthItems = <Widget>[]; // Divider, Padding(カラー行), _CtxFontSizeRow等
    for (final w in items) {
      if (w is Divider || w is _CtxFontSizeRow || (w is Padding && w.child is Row)) {
        fullWidthItems.add(w);
      } else {
        actionItems.add(w);
      }
    }
    // 半分に分割
    final mid = (actionItems.length / 2).ceil();
    final leftCol = actionItems.sublist(0, mid);
    final rightCol = actionItems.sublist(mid);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: leftCol,
              ),
            ),
            Container(width: 1, color: Colors.white10,
                height: mid * 46.0),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: rightCol,
              ),
            ),
          ],
        ),
        ...fullWidthItems,
      ],
    );
  }

  void _showConnectionDeleteOverlay(
      NodeConnection conn, Offset globalPos, MindMapProvider provider,
      {bool forceMulti = false}) {
    _removeOverlay();
    final allSelected = List.of(_selectedConnections);
    final displayCount = forceMulti ? allSelected.length : allSelected.length;
    _overlayEntry = OverlayEntry(
      builder: (_) => _ConnectionActionOverlay(
        screenPos: globalPos,
        connection: conn,
        selectedCount: displayCount,
        onClose: () {
          _removeOverlay();
        },
        onDelete: () {
          _resetInteractionState();
          for (final c in allSelected) {
            provider.disconnectNodes(c.fromId, c.toId);
          }
          _selectedConnections.clear();
        },
        onStrokeWidthChanged: (w) {
          provider.updateConnections(allSelected, strokeWidth: w);
        },
        onShowArrowChanged: (v) {
          provider.updateConnections(allSelected, showArrow: v);
        },
        onArrowHeadScaleChanged: (s) {
          provider.updateConnections(allSelected, arrowHeadScale: s);
        },
        onReverse: () {
          _resetInteractionState();
          for (final c in allSelected) {
            provider.reverseConnection(c.fromId, c.toId);
          }
        },
      ),
    );
    Overlay.of(context).insert(_overlayEntry!);
  }

  // ─── インラインタイトル編集 ───────────────────────────────────────────

  void _startInlineTitleEdit(BuildContext ctx, MindMapNode node) {
    _removeOverlay();
    final titleCtrl = TextEditingController(text: node.title);
    final memoCtrl = TextEditingController(text: node.memoText ?? '');
    showDialog(
      context: ctx,
      barrierColor: Colors.transparent,
      builder: (dctx) => _InlineTitleDialog(
        node: node,
        titleController: titleCtrl,
        memoController: memoCtrl,
        onSave: (title, memo) {
          final provider = ctx.read<MindMapProvider>();
          provider.updateNodeTitle(node.id, title);
          provider.updateNodeMemo(node.id, memo);
        },
      ),
    );
  }

  // ─── AIダイアログ ──────────────────────────────────────────────────────────

  void _showAIDialog(BuildContext ctx, String nodeId) {
    final provider = ctx.read<MindMapProvider>();
    final node = provider.nodes[nodeId];
    if (node == null) return;

    // APIキー未設定の場合は設定ダイアログ
    if (!provider.hasGeminiKey) {
      _showGeminiKeyDialog(ctx, provider, () => _showAIDialog(ctx, nodeId));
      return;
    }

    showDialog(
      context: ctx,
      builder: (dctx) => AlertDialog(
        backgroundColor: const Color(0xFF2A2A3E),
        title: Row(children: [
          Container(
            width: 28, height: 28,
            decoration: const BoxDecoration(
                color: Color(0xFFBA68C8), shape: BoxShape.circle),
            child: const Icon(Icons.auto_awesome_rounded,
                color: Colors.white, size: 16),
          ),
          const SizedBox(width: 10),
          Expanded(child: Text('AI — ${node.title}',
              style: const TextStyle(color: Colors.white, fontSize: 14),
              overflow: TextOverflow.ellipsis)),
          // モデルバッジ (Flash / Pro)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: (provider.aiModelTier == 'pro'
                      ? const Color(0xFFBA68C8)
                      : const Color(0xFF4FC3F7))
                  .withValues(alpha: 0.25),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                  color: (provider.aiModelTier == 'pro'
                          ? const Color(0xFFBA68C8)
                          : const Color(0xFF4FC3F7))
                      .withValues(alpha: 0.6)),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(
                provider.aiModelTier == 'pro'
                    ? Icons.auto_awesome_rounded
                    : Icons.flash_on_rounded,
                size: 10,
                color: provider.aiModelTier == 'pro'
                    ? const Color(0xFFBA68C8)
                    : const Color(0xFF4FC3F7),
              ),
              const SizedBox(width: 3),
              Text(
                provider.aiModelTier == 'pro' ? 'Pro' : 'Flash',
                style: TextStyle(
                  color: provider.aiModelTier == 'pro'
                      ? const Color(0xFFBA68C8)
                      : const Color(0xFF4FC3F7),
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ]),
          ),
        ]),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          // 親要素を説明
          _AiOptionTile(
            icon: Icons.description_rounded,
            label: '親要素を説明',
            subtitle: '「${node.title}」の説明を子ノードに追加',
            color: const Color(0xFF4FC3F7),
            onTap: () {
              Navigator.pop(dctx);
              _runAiTask(ctx, nodeId, 'explain');
            },
          ),
          const SizedBox(height: 8),
          // 子ノードを作成
          _AiOptionTile(
            icon: Icons.account_tree_rounded,
            label: '子ノードを作成',
            subtitle: provider.aiDepth >= 2
                ? '子${provider.aiChildMin}〜${provider.aiChildMax}個＋孫${provider.aiGrandchildMin}〜${provider.aiGrandchildMax}個'
                : '子ノード${provider.aiChildMin}〜${provider.aiChildMax}個を自動生成',
            color: const Color(0xFF43B97F),
            onTap: () {
              Navigator.pop(dctx);
              _runAiTask(ctx, nodeId, 'children');
            },
          ),
          const SizedBox(height: 8),
          // カスタムプロンプト
          _AiOptionTile(
            icon: Icons.chat_rounded,
            label: 'カスタム質問',
            subtitle: '自分で質問を書いてAIに回答させる',
            color: const Color(0xFFBA68C8),
            onTap: () {
              Navigator.pop(dctx);
              _showAiCustomPromptDialog(ctx, nodeId);
            },
          ),
          const SizedBox(height: 12),
          // 生成設定
          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            GestureDetector(
              onTap: () {
                Navigator.pop(dctx);
                _showAiSettingsDialog(ctx, provider, () => _showAIDialog(ctx, nodeId));
              },
              child: const Text('生成設定',
                  style: TextStyle(color: Colors.white38, fontSize: 10,
                      decoration: TextDecoration.underline,
                      decorationColor: Colors.white38)),
            ),
            const SizedBox(width: 16),
            // APIキー変更
            GestureDetector(
              onTap: () {
                Navigator.pop(dctx);
                _showGeminiKeyDialog(ctx, provider, null);
              },
              child: const Text('APIキーを変更',
                  style: TextStyle(color: Colors.white38, fontSize: 10,
                      decoration: TextDecoration.underline,
                      decorationColor: Colors.white38)),
            ),
          ]),
        ]),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dctx),
            child: const Text('閉じる', style: TextStyle(color: Colors.white54)),
          ),
        ],
      ),
    );
  }

  void _showAiCustomPromptDialog(BuildContext ctx, String nodeId) {
    final promptCtrl = TextEditingController();
    showDialog(
      context: ctx,
      builder: (dctx) => AlertDialog(
        backgroundColor: const Color(0xFF2A2A3E),
        title: Row(children: [
          Container(
            width: 24, height: 24,
            decoration: const BoxDecoration(
                color: Color(0xFFBA68C8), shape: BoxShape.circle),
            child: const Icon(Icons.chat_rounded, color: Colors.white, size: 14),
          ),
          const SizedBox(width: 8),
          const Text('カスタム質問', style: TextStyle(color: Colors.white, fontSize: 14)),
        ]),
        content: TextField(
          controller: promptCtrl,
          autofocus: true,
          maxLines: 4,
          minLines: 2,
          style: const TextStyle(color: Colors.white, fontSize: 13),
          decoration: InputDecoration(
            filled: true,
            fillColor: Colors.white.withValues(alpha: 0.07),
            hintText: '質問を入力...',
            hintStyle: const TextStyle(color: Colors.white30, fontSize: 12),
            border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none),
            contentPadding: const EdgeInsets.all(12),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dctx),
            child: const Text('キャンセル', style: TextStyle(color: Colors.white54)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFBA68C8)),
            onPressed: () {
              final prompt = promptCtrl.text.trim();
              if (prompt.isEmpty) return;
              Navigator.pop(dctx);
              _runAiTask(ctx, nodeId, 'custom', customPrompt: prompt);
            },
            child: const Text('送信'),
          ),
        ],
      ),
    );
  }

  void _runAiTask(BuildContext ctx, String nodeId, String type, {String? customPrompt}) {
    final provider = ctx.read<MindMapProvider>();
    // タスク開始前の累計値を記録（このタスク分の増分を計算するため）
    final baseInTokens = provider.totalInputTokens;
    final baseOutTokens = provider.totalOutputTokens;
    final baseCost = provider.totalCostUsd;
    final modelLabel = provider.aiModelTier == 'pro' ? 'Pro' : 'Flash';

    // ローディングスナックバー表示
    final messenger = ScaffoldMessenger.of(ctx);
    messenger.showSnackBar(SnackBar(
      content: Row(children: [
        const SizedBox(width: 18, height: 18,
            child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)),
        const SizedBox(width: 12),
        Text('$modelLabel が考えています...',
            style: const TextStyle(fontSize: 13)),
      ]),
      duration: const Duration(seconds: 120),
      backgroundColor: const Color(0xFF2A2A3E),
    ));

    Future<void> task;
    switch (type) {
      case 'explain':
        task = provider.aiExplainNode(nodeId);
        break;
      case 'children':
        task = provider.aiGenerateChildren(nodeId);
        break;
      case 'custom':
        task = provider.aiCustomPrompt(nodeId, customPrompt ?? '');
        break;
      default:
        return;
    }

    task.then((_) {
      // このタスクでの使用量の増分
      final inT = provider.totalInputTokens - baseInTokens;
      final outT = provider.totalOutputTokens - baseOutTokens;
      final cost = provider.totalCostUsd - baseCost;
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(SnackBar(
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              const Icon(Icons.check_circle_rounded,
                  color: Colors.white, size: 18),
              const SizedBox(width: 8),
              Text('$modelLabel 生成完了',
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      fontWeight: FontWeight.w700)),
            ]),
            const SizedBox(height: 4),
            Text(
              '入力: ${_compactTokens(inT)} / 出力: ${_compactTokens(outT)} '
              '→ ${MindMapProvider.formatCost(cost)}',
              style: const TextStyle(
                  color: Colors.white70, fontSize: 11),
            ),
            Text(
              '累計: ${MindMapProvider.formatCost(provider.totalCostUsd)}',
              style: const TextStyle(
                  color: Colors.white54, fontSize: 10),
            ),
          ],
        ),
        backgroundColor: const Color(0xFF43B97F),
        duration: const Duration(seconds: 5),
      ));
    }).catchError((e) {
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(SnackBar(
        content: Text('AIエラー: $e'),
        backgroundColor: Colors.redAccent,
        duration: const Duration(seconds: 4),
      ));
    });
  }

  /// トークン数を読みやすく整形
  static String _compactTokens(int n) {
    if (n < 1000) return '$n';
    if (n < 10000) return '${(n / 1000).toStringAsFixed(1)}K';
    return '${(n / 1000).round()}K';
  }

  void _showGeminiKeyDialog(BuildContext ctx, MindMapProvider provider, VoidCallback? onDone) {
    final ctrl = TextEditingController();
    final hasKey = provider.hasGeminiKey;
    void doSaveKey(BuildContext dctx) async {
      final key = ctrl.text.trim();
      if (key.isEmpty) return;
      await provider.setGeminiApiKey(key);
      Navigator.pop(dctx);
      if (onDone != null) onDone();
    }
    showDialog(
      context: ctx,
      builder: (dctx) => AlertDialog(
        backgroundColor: const Color(0xFF2A2A3E),
        title: const Text('Gemini APIキー設定',
            style: TextStyle(color: Colors.white, fontSize: 14)),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text(
            'Google AI Studio (aistudio.google.com) から\n無料のAPIキーを取得して入力してください',
            style: TextStyle(color: Colors.white54, fontSize: 11),
            textAlign: TextAlign.center,
          ),
          if (hasKey)
            const Padding(
              padding: EdgeInsets.only(top: 6),
              child: Text('※ APIキーは設定済みです',
                  style: TextStyle(color: Color(0xFF43B97F), fontSize: 10)),
            ),
          const SizedBox(height: 12),
          TextField(
            controller: ctrl,
            style: const TextStyle(color: Colors.white, fontSize: 13,
                fontFamily: 'monospace'),
            decoration: InputDecoration(
              filled: true,
              fillColor: Colors.white.withValues(alpha: 0.07),
              hintText: 'ここへAPIキーを入力してください',
              hintStyle: const TextStyle(color: Colors.white24, fontSize: 12),
              border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none),
              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            ),
            onSubmitted: (_) => doSaveKey(dctx),
          ),
        ]),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dctx),
            child: const Text('キャンセル', style: TextStyle(color: Colors.white54)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFBA68C8)),
            onPressed: () => doSaveKey(dctx),
            child: const Text('保存'),
          ),
        ],
      ),
    );
  }

  // ─── AI生成設定ダイアログ ────────────────────────────────────────────────

  void _showAiSettingsDialog(BuildContext ctx, MindMapProvider provider, VoidCallback? onDone) {
    int depth = provider.aiDepth;
    int childMin = provider.aiChildMin;
    int childMax = provider.aiChildMax;
    int gcMin = provider.aiGrandchildMin;
    int gcMax = provider.aiGrandchildMax;
    String modelTier = provider.aiModelTier;

    showDialog(
      context: ctx,
      builder: (dctx) {
        return StatefulBuilder(builder: (sbCtx, setSt) {
          return AlertDialog(
            backgroundColor: const Color(0xFF2A2A3E),
            title: Row(children: [
              Container(
                width: 24, height: 24,
                decoration: const BoxDecoration(
                    color: Color(0xFF43B97F), shape: BoxShape.circle),
                child: const Icon(Icons.tune_rounded, color: Colors.white, size: 14),
              ),
              const SizedBox(width: 8),
              const Text('AI生成設定',
                  style: TextStyle(color: Colors.white, fontSize: 14)),
            ]),
            content: SingleChildScrollView(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                // ── モデル選択 ──
                const Align(
                  alignment: Alignment.centerLeft,
                  child: Text('モデル',
                      style: TextStyle(color: Colors.white70, fontSize: 12,
                          fontWeight: FontWeight.bold)),
                ),
                const SizedBox(height: 6),
                Row(children: [
                  Expanded(
                    child: GestureDetector(
                      onTap: () => setSt(() => modelTier = 'flash'),
                      child: Container(
                        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
                        decoration: BoxDecoration(
                          color: modelTier == 'flash'
                              ? const Color(0xFF4FC3F7).withValues(alpha: 0.25)
                              : Colors.white.withValues(alpha: 0.05),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: modelTier == 'flash'
                                ? const Color(0xFF4FC3F7)
                                : Colors.white12,
                            width: 1.5,
                          ),
                        ),
                        child: Column(mainAxisSize: MainAxisSize.min, children: [
                          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                            Icon(Icons.flash_on_rounded,
                                color: modelTier == 'flash' ? const Color(0xFF4FC3F7) : Colors.white38,
                                size: 18),
                            const SizedBox(width: 4),
                            Text('Flash',
                                style: TextStyle(
                                    color: modelTier == 'flash' ? Colors.white : Colors.white54,
                                    fontSize: 12, fontWeight: FontWeight.bold)),
                          ]),
                          const SizedBox(height: 2),
                          Text('\$0.30/M入力\n\$2.50/M出力',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                  color: modelTier == 'flash'
                                      ? Colors.white70
                                      : Colors.white38,
                                  fontSize: 9)),
                          const SizedBox(height: 2),
                          const Text('速い・安い',
                              style: TextStyle(color: Colors.white54, fontSize: 9)),
                        ]),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: GestureDetector(
                      onTap: () => setSt(() => modelTier = 'pro'),
                      child: Container(
                        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
                        decoration: BoxDecoration(
                          color: modelTier == 'pro'
                              ? const Color(0xFFBA68C8).withValues(alpha: 0.25)
                              : Colors.white.withValues(alpha: 0.05),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: modelTier == 'pro'
                                ? const Color(0xFFBA68C8)
                                : Colors.white12,
                            width: 1.5,
                          ),
                        ),
                        child: Column(mainAxisSize: MainAxisSize.min, children: [
                          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                            Icon(Icons.auto_awesome_rounded,
                                color: modelTier == 'pro' ? const Color(0xFFBA68C8) : Colors.white38,
                                size: 18),
                            const SizedBox(width: 4),
                            Text('Pro',
                                style: TextStyle(
                                    color: modelTier == 'pro' ? Colors.white : Colors.white54,
                                    fontSize: 12, fontWeight: FontWeight.bold)),
                          ]),
                          const SizedBox(height: 2),
                          Text('\$1.25/M入力\n\$10.00/M出力',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                  color: modelTier == 'pro'
                                      ? Colors.white70
                                      : Colors.white38,
                                  fontSize: 9)),
                          const SizedBox(height: 2),
                          const Text('高精度',
                              style: TextStyle(color: Colors.white54, fontSize: 9)),
                        ]),
                      ),
                    ),
                  ),
                ]),
                const SizedBox(height: 16),
                // ── 生成深さ ──
                const Align(
                  alignment: Alignment.centerLeft,
                  child: Text('生成の深さ',
                      style: TextStyle(color: Colors.white70, fontSize: 12,
                          fontWeight: FontWeight.bold)),
                ),
                const SizedBox(height: 6),
                Row(children: [
                  Expanded(
                    child: GestureDetector(
                      onTap: () => setSt(() => depth = 1),
                      child: Container(
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        decoration: BoxDecoration(
                          color: depth == 1
                              ? const Color(0xFF43B97F).withValues(alpha: 0.25)
                              : Colors.white.withValues(alpha: 0.05),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: depth == 1
                                ? const Color(0xFF43B97F)
                                : Colors.white12,
                            width: 1.5,
                          ),
                        ),
                        child: Column(mainAxisSize: MainAxisSize.min, children: [
                          Icon(Icons.account_tree_rounded,
                              color: depth == 1 ? const Color(0xFF43B97F) : Colors.white38,
                              size: 20),
                          const SizedBox(height: 4),
                          Text('子ノードのみ',
                              style: TextStyle(
                                  color: depth == 1 ? Colors.white : Colors.white54,
                                  fontSize: 11, fontWeight: FontWeight.bold)),
                        ]),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: GestureDetector(
                      onTap: () => setSt(() => depth = 2),
                      child: Container(
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        decoration: BoxDecoration(
                          color: depth == 2
                              ? const Color(0xFFBA68C8).withValues(alpha: 0.25)
                              : Colors.white.withValues(alpha: 0.05),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: depth == 2
                                ? const Color(0xFFBA68C8)
                                : Colors.white12,
                            width: 1.5,
                          ),
                        ),
                        child: Column(mainAxisSize: MainAxisSize.min, children: [
                          Icon(Icons.share_rounded,
                              color: depth == 2 ? const Color(0xFFBA68C8) : Colors.white38,
                              size: 20),
                          const SizedBox(height: 4),
                          Text('子＋孫ノード',
                              style: TextStyle(
                                  color: depth == 2 ? Colors.white : Colors.white54,
                                  fontSize: 11, fontWeight: FontWeight.bold)),
                        ]),
                      ),
                    ),
                  ),
                ]),
                const SizedBox(height: 16),
                // ── 子ノード数 ──
                const Align(
                  alignment: Alignment.centerLeft,
                  child: Text('子ノードの数 (1〜50)',
                      style: TextStyle(color: Colors.white70, fontSize: 12,
                          fontWeight: FontWeight.bold)),
                ),
                const SizedBox(height: 6),
                Row(children: [
                  const Text('最小', style: TextStyle(color: Colors.white54, fontSize: 11)),
                  const SizedBox(width: 8),
                  _AiCountSelector(
                    value: childMin,
                    min: 1,
                    max: 50,
                    onChanged: (v) => setSt(() {
                      childMin = v;
                      if (childMax < childMin) childMax = childMin;
                    }),
                  ),
                  const SizedBox(width: 16),
                  const Text('最大', style: TextStyle(color: Colors.white54, fontSize: 11)),
                  const SizedBox(width: 8),
                  _AiCountSelector(
                    value: childMax,
                    min: childMin,
                    max: 50,
                    onChanged: (v) => setSt(() => childMax = v),
                  ),
                ]),
                // ── 孫ノード数（depth==2のとき表示） ──
                if (depth >= 2) ...[
                  const SizedBox(height: 16),
                  const Align(
                    alignment: Alignment.centerLeft,
                    child: Text('孫ノードの数（子ノード1つあたり、1〜50）',
                        style: TextStyle(color: Colors.white70, fontSize: 12,
                            fontWeight: FontWeight.bold)),
                  ),
                  const SizedBox(height: 6),
                  Row(children: [
                    const Text('最小', style: TextStyle(color: Colors.white54, fontSize: 11)),
                    const SizedBox(width: 8),
                    _AiCountSelector(
                      value: gcMin,
                      min: 1,
                      max: 50,
                      onChanged: (v) => setSt(() {
                        gcMin = v;
                        if (gcMax < gcMin) gcMax = gcMin;
                      }),
                    ),
                    const SizedBox(width: 16),
                    const Text('最大', style: TextStyle(color: Colors.white54, fontSize: 11)),
                    const SizedBox(width: 8),
                    _AiCountSelector(
                      value: gcMax,
                      min: gcMin,
                      max: 50,
                      onChanged: (v) => setSt(() => gcMax = v),
                    ),
                  ]),
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Colors.orangeAccent.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(children: [
                      const Icon(Icons.info_outline_rounded,
                          color: Colors.orangeAccent, size: 14),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '孫ノード生成はAPI呼び出しが増えるため\n時間とコストがかかる場合があります',
                          style: TextStyle(
                              color: Colors.orangeAccent.withValues(alpha: 0.8),
                              fontSize: 10),
                        ),
                      ),
                    ]),
                  ),
                ],
                // ── 累計使用量 ──
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.04),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.white12),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(children: [
                        const Icon(Icons.analytics_outlined,
                            color: Colors.white54, size: 14),
                        const SizedBox(width: 6),
                        const Text('累計使用量',
                            style: TextStyle(
                                color: Colors.white70,
                                fontSize: 11,
                                fontWeight: FontWeight.bold)),
                        const Spacer(),
                        GestureDetector(
                          onTap: () async {
                            final confirm = await showDialog<bool>(
                              context: sbCtx,
                              builder: (cctx) => AlertDialog(
                                backgroundColor: const Color(0xFF2A2A3E),
                                title: const Text('累計リセット',
                                    style: TextStyle(
                                        color: Colors.white, fontSize: 14)),
                                content: const Text(
                                    '累計使用量をゼロに戻します。\nよろしいですか？',
                                    style: TextStyle(
                                        color: Colors.white70, fontSize: 13)),
                                actions: [
                                  TextButton(
                                    onPressed: () =>
                                        Navigator.pop(cctx, false),
                                    child: const Text('キャンセル',
                                        style: TextStyle(
                                            color: Colors.white54)),
                                  ),
                                  ElevatedButton(
                                    style: ElevatedButton.styleFrom(
                                        backgroundColor:
                                            Colors.redAccent),
                                    onPressed: () =>
                                        Navigator.pop(cctx, true),
                                    child: const Text('リセット'),
                                  ),
                                ],
                              ),
                            );
                            if (confirm == true) {
                              await provider.resetUsageTotals();
                              setSt(() {});
                            }
                          },
                          child: const Text('リセット',
                              style: TextStyle(
                                  color: Colors.redAccent,
                                  fontSize: 10,
                                  decoration: TextDecoration.underline)),
                        ),
                      ]),
                      const SizedBox(height: 4),
                      Text(
                        '入力: ${provider.totalInputTokens} tokens',
                        style: const TextStyle(
                            color: Colors.white60, fontSize: 10),
                      ),
                      Text(
                        '出力: ${provider.totalOutputTokens} tokens',
                        style: const TextStyle(
                            color: Colors.white60, fontSize: 10),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        MindMapProvider.formatCost(provider.totalCostUsd),
                        style: const TextStyle(
                            color: Color(0xFF43B97F),
                            fontSize: 12,
                            fontWeight: FontWeight.bold),
                      ),
                    ],
                  ),
                ),
              ]),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dctx),
                child: const Text('キャンセル', style: TextStyle(color: Colors.white54)),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF43B97F)),
                onPressed: () {
                  provider.aiDepth = depth;
                  provider.aiChildMin = childMin;
                  provider.aiChildMax = childMax;
                  provider.aiGrandchildMin = gcMin;
                  provider.aiGrandchildMax = gcMax;
                  provider.aiModelTier = modelTier;
                  provider.saveAiSettings();
                  Navigator.pop(dctx);
                  if (onDone != null) onDone();
                },
                child: const Text('保存'),
              ),
            ],
          );
        });
      },
    );
  }

  // ─── リンク編集 ──────────────────────────────────────────────────────────

  void _editLink(BuildContext ctx, MindMapNode node) {
    // 既存のURL（youtubeUrl or linkUrl）を初期値に
    final existingUrl = (node.linkUrl ?? '').isNotEmpty
        ? node.linkUrl!
        : (node.youtubeUrl ?? '');
    final ctrl = TextEditingController(text: existingUrl);
    void doSave(BuildContext dctx) {
      final url = ctrl.text.trim();
      final prov = ctx.read<MindMapProvider>();
      // プレイリストURL検出
      final playlistId = _extractPlaylistId(url);
      if (playlistId != null) {
        Navigator.pop(dctx);
        _loadPlaylistVideos(playlistId, node, prov);
        return;
      }
      // チャンネルURL検出
      final channelInfo = _extractChannelInfo(url);
      if (channelInfo != null) {
        Navigator.pop(dctx);
        _pickChannelMode().then((mode) {
          if (mode == null) return;
          prov.setChannelMode(mode);
          _loadPlaylistVideos(channelInfo.$1, node, prov,
              customUrl: channelInfo.$2,
              isChannel: true,
              channelMode: mode);
        });
        return;
      }
      // YouTube URLかどうか判定
      final videoId = NodeWidget.extractVideoId(url);
      if (videoId != null) {
        prov.updateNodeYoutube(node.id, url);
        prov.updateNodeLink(node.id, '');
        Navigator.pop(dctx);
        _fetchYoutubeTitle(videoId, node.id, prov, force: true);
      } else if (NodeWidget.isMp4Url(url)) {
        prov.updateNodeYoutube(node.id, url);
        prov.updateNodeLink(node.id, '');
        Navigator.pop(dctx);
        prov.generateVideoThumbnail(node.id);
      } else {
        prov.updateNodeLink(node.id, url);
        prov.updateNodeYoutube(node.id, '');
        Navigator.pop(dctx);
      }
    }
    showDialog(
      context: ctx,
      builder: (dctx) => AlertDialog(
        backgroundColor: const Color(0xFF2A2A3E),
        title: Row(children: [
          Container(
              width: 28,
              height: 28,
              decoration: const BoxDecoration(
                  color: Color(0xFF4FC3F7), shape: BoxShape.circle),
              child: const Icon(Icons.link_rounded,
                  color: Colors.white, size: 18)),
          const SizedBox(width: 10),
          const Text('リンク',
              style: TextStyle(color: Colors.white, fontSize: 16)),
        ]),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          style: const TextStyle(color: Colors.white, fontSize: 14),
          keyboardType: TextInputType.url,
          decoration: InputDecoration(
            filled: true,
            fillColor: Colors.white.withValues(alpha: 0.07),
            hintText: 'https://...',
            hintStyle: const TextStyle(color: Colors.white38, fontSize: 13),
            border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none),
            prefixIcon: const Icon(Icons.link_rounded,
                color: Colors.white38, size: 18),
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          ),
          onSubmitted: (_) => doSave(dctx),
        ),
        actions: [
          if (existingUrl.isNotEmpty)
            TextButton(
                onPressed: () {
                  final prov = ctx.read<MindMapProvider>();
                  prov.updateNodeLink(node.id, '');
                  prov.updateNodeYoutube(node.id, '');
                  Navigator.pop(dctx);
                },
                child: const Text('削除',
                    style: TextStyle(color: Colors.redAccent))),
          TextButton(
              onPressed: () => Navigator.pop(dctx),
              child: const Text('キャンセル',
                  style: TextStyle(color: Colors.white54))),
          ElevatedButton(
            onPressed: () => doSave(dctx),
            style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF4FC3F7)),
            child: const Text('保存'),
          ),
        ],
      ),
    );
  }

  // ─── メモ編集 ──────────────────────────────────────────────────────────────

  void _editMemo(BuildContext ctx, MindMapNode node) {
    final ctrl = TextEditingController(text: node.memoText ?? '');
    void doSave(BuildContext dctx) {
      ctx.read<MindMapProvider>().updateNodeMemo(node.id, ctrl.text);
      Navigator.pop(dctx);
    }
    showDialog(
      context: ctx,
      builder: (dctx) => KeyboardListener(
        focusNode: FocusNode(),
        autofocus: false,
        onKeyEvent: (event) {
          if (event is KeyDownEvent &&
              event.logicalKey == LogicalKeyboardKey.escape) {
            doSave(dctx);
          }
        },
        child: AlertDialog(
        backgroundColor: const Color(0xFF2A2A3E),
        title: Row(children: [
          Container(
              width: 28,
              height: 28,
              decoration: const BoxDecoration(
                  color: Color(0xFF43B97F), shape: BoxShape.circle),
              child: const Icon(Icons.note_rounded,
                  color: Colors.white, size: 18)),
          const SizedBox(width: 10),
          const Text('メモ',
              style: TextStyle(color: Colors.white, fontSize: 16)),
        ]),
        content: SizedBox(
          height: 200,
          child: TextField(
            controller: ctrl,
            autofocus: true,
            maxLines: null,
            expands: true,
            textAlignVertical: TextAlignVertical.top,
            style: const TextStyle(color: Colors.white, fontSize: 14),
            decoration: InputDecoration(
              filled: true,
              fillColor: Colors.white.withValues(alpha: 0.07),
              hintText: 'メモを入力...',
              hintStyle: const TextStyle(color: Colors.white38, fontSize: 13),
              border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none),
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            ),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dctx),
              child: const Text('キャンセル',
                  style: TextStyle(color: Colors.white54))),
          ElevatedButton(
            onPressed: () => doSave(dctx),
            style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF43B97F)),
            child: const Text('保存'),
          ),
        ],
      ),
      ),
    );
  }

  // ─── Build ───────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return Consumer<MindMapProvider>(builder: (context, provider, _) {
      if (provider.pages.isEmpty) {
        return const Scaffold(
          backgroundColor: Color(0xFF0F0F1A),
          body: Center(child: CircularProgressIndicator()),
        );
      }
      final pageId = provider.currentPage.id;
      final ctrl = _ctrlFor(pageId);

      return KeyboardListener(
        focusNode: _keyboardFocusNode,
        autofocus: true,
        onKeyEvent: (event) {
          if (!_isDesktop) return;
          // Ctrl/Meta リリース検知: 複数選択された接続線のメニューを表示
          if (event is KeyUpEvent &&
              (event.logicalKey == LogicalKeyboardKey.controlLeft ||
                  event.logicalKey == LogicalKeyboardKey.controlRight ||
                  event.logicalKey == LogicalKeyboardKey.metaLeft ||
                  event.logicalKey == LogicalKeyboardKey.metaRight)) {
            // 他のCtrl/Metaがまだ押されていないか確認
            final stillPressed = HardwareKeyboard.instance.isControlPressed ||
                HardwareKeyboard.instance.isMetaPressed;
            if (!stillPressed) {
              // ── ノード複数選択 → 単品と同スタイルのフローティングオーバーレイ ──
              if (_rangeSelectedIds.length >= 2 && _selectedConnections.isEmpty) {
                _showMultiNodeActionOverlay(context, provider, ctrl);
                return;
              }
              // ── 接続線複数選択 → 接続設定オーバーレイ ──
              if (_connOverlayPendingOnCtrlUp &&
                  _selectedConnections.isNotEmpty &&
                  _lastCtrlConnectionTapPos != null) {
                _connOverlayPendingOnCtrlUp = false;
                final isMulti = _connOverlayIsMulti;
                _connOverlayIsMulti = false;
                final pos = _lastCtrlConnectionTapPos!;
                if (isMulti) {
                  _showConnectionDeleteOverlay(
                      _selectedConnections.first, pos, provider,
                      forceMulti: true);
                } else {
                  _showConnectionDeleteOverlay(
                      _selectedConnections.first, pos, provider);
                }
              }
            }
            return;
          }
          if (event is! KeyDownEvent) return;
          final isCtrl = HardwareKeyboard.instance.isControlPressed ||
              HardwareKeyboard.instance.isMetaPressed;
          final isShift = HardwareKeyboard.instance.isShiftPressed;

          // Escape: 検索パネルが開いていれば先に閉じる
          if (event.logicalKey == LogicalKeyboardKey.escape && _searchVisible) {
            setState(() { _searchVisible = false; _searchResultIds = []; });
            _keyboardFocusNode.requestFocus();
            return;
          }

          // Escape: 選択・モードを解除
          if (event.logicalKey == LogicalKeyboardKey.escape) {
            if (_settingRefMode) {
              setState(() => _settingRefMode = false);
              return;
            }
            if (_rangeSelectMode) {
              setState(() {
                _rangeSelectMode = false;
                _rangeSelectedIds.clear();
                _rangeStart = null;
                _rangeEnd = null;
              });
            } else if (_moveModeNodeId != null || _actionNodeId != null ||
                _selectedConnections.isNotEmpty) {
              _resetInteractionState();
            }
            return;
          }

          // Ctrl+F: 検索パネルを開く
          if (isCtrl && !isShift &&
              event.logicalKey == LogicalKeyboardKey.keyF) {
            setState(() {
              _searchVisible = true;
              _searchReplaceExpanded = false;
              _searchQuery = '';
              _searchCtrl.clear();
              _replaceCtrl.clear();
              _searchResultIds = [];
              _searchResultIndex = 0;
            });
            WidgetsBinding.instance
                .addPostFrameCallback((_) => _searchFocusNode.requestFocus());
            return;
          }

          // 検索パネル表示中はキャンバスショートカットを無効化
          if (_searchVisible) return;

          // Ctrl キー単独押し → ノード選択中なら範囲選択モードへ切り替え
          if ((event.logicalKey == LogicalKeyboardKey.controlLeft ||
                  event.logicalKey == LogicalKeyboardKey.controlRight) &&
              !isShift &&
              _actionNodeId != null &&
              !_rangeSelectMode) {
            final selId = _actionNodeId!;
            _removeOverlay();
            setState(() {
              _rangeSelectMode = true;
              _rangeSelectedIds.clear();
              _rangeSelectedIds.add(selId);
            });
            return;
          }

          // ── カスタムキーバインドを含めてコマンドを解決 ──────────────────────
          final keyCombo = _getPressedKeyCombo(event);
          final commandId = _commandForKeyCombo(keyCombo);

          // ────────────────────────────────────────────────────────────────────
          // コマンド実行
          // ────────────────────────────────────────────────────────────────────
          if (commandId == 'undo') {
            provider.undo();
          } else if (commandId == 'redo') {
            provider.redo();
          } else if (commandId == 'copy') {
            if (_rangeSelectedIds.isNotEmpty) {
              _handleCopy(provider);
            } else if (_actionNodeId != null) {
              _handleSingleNodeCopy(_actionNodeId!, provider);
            }
          } else if (commandId == 'paste') {
            _handlePaste(provider);
          } else if (commandId == 'newNode') {
            // 新規ノード作成＆即タイトル編集
            final s = View.of(context).physicalSize /
                View.of(context).devicePixelRatio;
            final center =
                _globalToCanvas(Offset(s.width / 2, s.height / 2), ctrl);
            provider.addNodeAtCenter(center - const Offset(80, 21));
            final nodeId = provider.selectedNodeId;
            if (nodeId != null) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!mounted) return;
                final node = provider.nodes[nodeId];
                if (node != null) _startInlineTitleEdit(context, node);
              });
            }
          } else if (commandId == 'group') {
            // グループ化/グループ解除トグル
            if (_rangeSelectedIds.isNotEmpty) {
              String? matchedGroup;
              for (final e in provider.namedGroups.entries) {
                final validIds = e.value.where(
                    (id) => provider.nodes.containsKey(id)).toSet();
                if (validIds.isNotEmpty &&
                    validIds.length == _rangeSelectedIds.length &&
                    validIds.every((id) => _rangeSelectedIds.contains(id))) {
                  matchedGroup = e.key;
                  break;
                }
              }
              if (matchedGroup != null) {
                provider.removeNamedGroup(matchedGroup);
                if (mounted) {
                  final name = matchedGroup.isEmpty ? '（名前なし）' : matchedGroup;
                  ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                    content: Text('グループ「$name」を解除しました'),
                    backgroundColor: Colors.redAccent,
                    duration: const Duration(seconds: 2),
                  ));
                }
              } else {
                _showNameGroupDialog(context, provider);
              }
            }
          } else if (commandId == 'selectAll') {
            // 接続選択中→全接続選択、それ以外→全ノード選択
            if (_selectedConnections.isNotEmpty) {
              final mq = MediaQuery.of(context);
              final overlayPos = _lastCtrlConnectionTapPos ??
                  Offset(mq.size.width / 2, mq.size.height / 2);
              setState(() {
                _selectedConnections.clear();
                final hidden = provider.hiddenNodeIds;
                final visibleConns = provider.connections.where((c) =>
                    !hidden.contains(c.fromId) && !hidden.contains(c.toId));
                _selectedConnections.addAll(visibleConns);
                _connOverlayPendingOnCtrlUp = true;
                _connOverlayIsMulti = true;
                _lastCtrlConnectionTapPos = overlayPos;
              });
            } else {
              setState(() {
                _rangeSelectMode = true;
                _rangeSelectedIds.clear();
                final hidden = provider.hiddenNodeIds;
                for (final n in provider.nodes.values) {
                  if (!hidden.contains(n.id)) _rangeSelectedIds.add(n.id);
                }
              });
            }
          } else if (commandId == 'openDrawer') {
            if (_scaffoldKey.currentState?.isDrawerOpen == true) {
              _scaffoldKey.currentState?.closeDrawer();
            } else {
              _scaffoldKey.currentState?.openDrawer();
            }
          } else if (commandId == 'cloudUpload') {
            _syncCurrentPageToCloud(provider);
          } else if (commandId == 'cloudDownload') {
            _showCloudDownloadDialog(context, provider);
          } else if (commandId == 'delete') {
            _handleDeleteKey(context, provider);
          } else if (commandId == 'cancelMode') {
            if (_rangeSelectMode) {
              setState(() {
                _rangeSelectMode = false;
                _rangeSelectedIds.clear();
                _rangeStart = null;
                _rangeEnd = null;
              });
            } else if (_moveModeNodeId != null || _actionNodeId != null ||
                _selectedConnections.isNotEmpty) {
              _resetInteractionState();
            }
          } else if (commandId == 'editTitle') {
            final selId = _actionNodeId ?? provider.selectedNodeId;
            if (selId != null) {
              final node = provider.nodes[selId];
              if (node != null) _startInlineTitleEdit(context, node);
            }
          } else if (commandId == 'editMemo') {
            final selId = _actionNodeId ?? provider.selectedNodeId;
            if (selId != null) {
              final node = provider.nodes[selId];
              if (node != null) {
                _removeOverlay();
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted) _editMemo(context, node);
                });
              }
            }
          } else {
            // ── コマンドに対応しない固定ショートカット ──────────────────────
            if (isCtrl && _getDigitIndex(event.logicalKey) != null) {
              // Ctrl+1〜9: マップを切り替え（変更不可）
              final idx = _getDigitIndex(event.logicalKey)!;
              if (idx < provider.pages.length) {
                provider.switchPage(idx);
                WidgetsBinding.instance
                    .addPostFrameCallback((_) => _centerOnRoot());
              }
            } else if (isCtrl && !isShift &&
                event.logicalKey == LogicalKeyboardKey.keyR) {
              // Ctrl+R: クラウドと比較して新しければダウンロード
              _autoSyncCurrentPage(context, provider);
            } else if (isCtrl && isShift &&
                event.logicalKey == LogicalKeyboardKey.keyP) {
              // Ctrl+Shift+P: 新規ページ作成（名前入力ダイアログ）
              _addPageDialog(context, provider);
            } else if (isCtrl && isShift &&
                event.logicalKey == LogicalKeyboardKey.keyD) {
              // Ctrl+Shift+D: 現在のマップを削除
              _deleteCurrentPageDialog(context, provider);
            } else if (event.logicalKey == LogicalKeyboardKey.backspace) {
              // Backspace: 削除（Delete のカスタムバインドとは独立）
              _handleDeleteKey(context, provider);
            } else if (event.logicalKey == LogicalKeyboardKey.arrowLeft ||
                event.logicalKey == LogicalKeyboardKey.arrowRight ||
                event.logicalKey == LogicalKeyboardKey.arrowUp ||
                event.logicalKey == LogicalKeyboardKey.arrowDown) {
              // 矢印キー: スクロール（変更不可）
              _handleArrowKey(event.logicalKey, ctrl);
            }
          }
        },
        child: DropTarget(
        onDragEntered: (_) => setState(() => _isDroppingFile = true),
        onDragExited: (_) => setState(() => _isDroppingFile = false),
        onDragDone: (details) async {
          setState(() => _isDroppingFile = false);
          if (details.files.isEmpty) return;
          await _handleDroppedFiles(details.files, provider, ctrl);
        },
        child: Scaffold(
        key: _scaffoldKey,
        backgroundColor: const Color(0xFF0F0F1A),
        drawer: _buildDrawer(context, provider),
        appBar: _buildAppBar(context, provider),
        body: Stack(
          children: [
            Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: (e) {
            if (_moveModeNodeId != null) {
              _onMoveModePointerDown(e, ctrl, provider);
            }
            // PC: Shift+ドラッグで即範囲選択を開始
            if (_isDesktop &&
                HardwareKeyboard.instance.isShiftPressed &&
                !_rangeSelectMode &&
                _moveModeNodeId == null) {
              final canvasPos = _globalToCanvas(e.position, ctrl);
              // ノード上ならスキップ
              bool onNode = false;
              for (final n in provider.nodes.values) {
                final r = Rect.fromLTWH(
                    n.position.dx, n.position.dy, n.width, n.visualHeight);
                if (r.contains(canvasPos)) { onNode = true; break; }
              }
              if (!onNode) {
                setState(() {
                  _rangeSelectMode = true;
                  _rangeSelectedIds.clear();
                  _rangeStart = canvasPos;
                  _rangeEnd = canvasPos;
                  _canvasLongPressActive = true;
                  _canvasLongPressStart = canvasPos;
                });
              }
            }
            // 範囲選択モードでドラッグ開始判定
            if (_rangeSelectMode && !_rangeDragging && _rangeSelectedIds.isNotEmpty) {
              final canvasPos = _globalToCanvas(e.position, ctrl);
              for (final id in _rangeSelectedIds) {
                final n = provider.nodes[id];
                if (n == null) continue;
                final r = Rect.fromLTWH(
                    n.position.dx, n.position.dy, n.width, n.visualHeight);
                if (r.contains(canvasPos)) {
                  setState(() {
                    _rangeDragging = true;
                    _rangeDragAnchor = canvasPos;
                    _rangeDragDelta = Offset.zero;
                  });
                  _lastDragGlobalPos = e.position;
                  _edgeScrollCtrl = ctrl;
                  _startEdgeScrollTimer();
                  break;
                }
              }
            }
          },
          onPointerMove: (e) {
            if (_moveModeNodeId != null) {
              _onMoveModePointerMove(e, ctrl);
            }
            // Shift+ドラッグ中: 矩形を拡張
            if (_canvasLongPressActive && _rangeSelectMode &&
                _rangeStart != null && !_rangeDragging) {
              final canvasPos = _globalToCanvas(e.position, ctrl);
              setState(() {
                _rangeEnd = canvasPos;
              });
            }
            // 範囲ドラッグ中: Listenerでノード移動を直接処理
            if (_rangeDragging && _rangeDragAnchor != null) {
              final canvasPos = _globalToCanvas(e.position, ctrl);
              setState(() {
                _rangeDragDelta = canvasPos - _rangeDragAnchor!;
              });
            }
            // ドラッグ中はカーソル位置を常時更新 + タイマー確保
            if (_rangeDragging || _moveModeNodeId != null) {
              _lastDragGlobalPos = e.position;
              _edgeScrollCtrl = ctrl;
              _startEdgeScrollTimer();
            }
          },
          onPointerUp: (e) {
            if (_moveModeNodeId != null) {
              _onMoveModePointerUp(e);
            }
            // Shift+ドラッグ選択の確定
            if (_canvasLongPressActive && _rangeSelectMode &&
                _rangeStart != null && _rangeEnd != null && !_rangeDragging) {
              final rect = Rect.fromPoints(_rangeStart!, _rangeEnd!);
              for (final node in provider.nodes.values) {
                final nodeRect = Rect.fromLTWH(node.position.dx,
                    node.position.dy, node.width, node.visualHeight);
                if (rect.overlaps(nodeRect)) {
                  _rangeSelectedIds.add(node.id);
                }
              }
              final emptySelection = _rangeSelectedIds.isEmpty;
              setState(() {
                _canvasLongPressActive = false;
                _canvasLongPressStart = null;
                _rangeStart = null;
                _rangeEnd = null;
                // 何も選択されなければ即モード解除
                if (emptySelection) {
                  _rangeSelectMode = false;
                }
              });
            }
            // 範囲ドラッグ終了
            if (_rangeDragging) {
              _stopEdgeScroll();
              provider.moveNodes(
                  Set.of(_rangeSelectedIds), _rangeDragDelta);
              setState(() {
                _rangeDragging = false;
                _rangeDragAnchor = null;
                _rangeDragDelta = Offset.zero;
              });
            }
          },
          onPointerCancel: (e) {
            if (_moveModeNodeId != null) {
              _onMoveModePointerCancel(e);
            }
          },
          child: _buildCanvas(context, provider, ctrl),
        ),
        // 下部ツールバー
        if (_moveModeNodeId == null && !_isDesktop)
          _buildBottomToolBar(context, provider, ctrl),
        // 基準位置設定モード中のバナー
        if (_settingRefMode)
          Positioned(
            top: 0, left: 0, right: 0,
            child: SafeArea(
              child: Center(
                child: Container(
                  margin: const EdgeInsets.only(top: 8),
                  padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
                  decoration: BoxDecoration(
                    color: const Color(0xFF43B97F).withValues(alpha: 0.9),
                    borderRadius: BorderRadius.circular(12),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.4),
                        blurRadius: 12,
                      ),
                    ],
                  ),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    const Icon(Icons.touch_app_rounded, color: Colors.white, size: 18),
                    const SizedBox(width: 8),
                    const Text('タップして基準位置を設定',
                        style: TextStyle(color: Colors.white, fontSize: 13,
                            fontWeight: FontWeight.w600)),
                    const SizedBox(width: 12),
                    GestureDetector(
                      onTap: () => setState(() => _settingRefMode = false),
                      child: Container(
                        padding: const EdgeInsets.all(4),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.2),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(Icons.close, color: Colors.white, size: 14),
                      ),
                    ),
                  ]),
                ),
              ),
            ),
          ),
          // 検索パネル
          if (_searchVisible) _buildSearchPanel(provider),
          // ドロップ中のオーバーレイ表示
          if (_isDroppingFile)
            Positioned.fill(
              child: IgnorePointer(
                child: Container(
                  color: const Color(0xFF6C63FF).withValues(alpha: 0.15),
                  child: Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 32, vertical: 20),
                      decoration: BoxDecoration(
                        color: const Color(0xFF1E1E32).withValues(alpha: 0.95),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                            color: const Color(0xFF6C63FF), width: 2),
                      ),
                      child: const Row(mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.file_upload_rounded,
                                color: Color(0xFF6C63FF), size: 28),
                            SizedBox(width: 12),
                            Text('ここにファイルをドロップ',
                                style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 16,
                                    fontWeight: FontWeight.w600)),
                          ]),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      ),
      );
    });
  }

  // YouTube FABを左下に表示するためのボディ内Stack — 廃止: _buildBottomToolBar に統合

  // ─── 下部ツールバー（横並び） ───────────────────────────────────────────────

  Widget _buildBottomToolBar(BuildContext context, MindMapProvider provider,
      TransformationController ctrl) {
    return Positioned(
      right: 0,
      left: 0,
      bottom: 0,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: _bottomBarOpen
              ? Row(
                  children: [
                    Expanded(
                      child: Container(
                        margin: const EdgeInsets.only(left: 12, right: 4),
                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
                        decoration: BoxDecoration(
                          color: const Color(0xFF1A1A2E).withValues(alpha: 0.95),
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.35),
                              blurRadius: 12,
                              offset: const Offset(0, 3),
                            ),
                          ],
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceAround,
                          children: [
                            _ToolBarBtn(
                              icon: Icons.link_rounded,
                              label: 'リンク挿入',
                              color: const Color(0xFF4FC3F7),
                              onTap: () {
                                _removeOverlay();
                                _addLinkNodeFromCanvas(context, provider, ctrl,
                                    Offset(MediaQuery.of(context).size.width / 2,
                                        MediaQuery.of(context).size.height / 2));
                              },
                            ),
                            _ToolBarBtn(
                              icon: Icons.attach_file_rounded,
                              label: 'ファイル',
                              color: const Color(0xFFFF6B6B),
                              onTap: () => _pickAndAttachFile(context, provider, ctrl),
                            ),
                            _ToolBarBtn(
                              icon: Icons.select_all_rounded,
                              label: '範囲選択',
                              color: const Color(0xFF4FC3F7),
                              onTap: () {
                                _removeOverlay();
                                setState(() {
                                  _rangeSelectMode = true;
                                  _rangeSelectedIds.clear();
                                });
                              },
                            ),
                            _ToolBarBtn(
                              icon: Icons.add_circle_rounded,
                              label: 'ノード',
                              color: const Color(0xFF6C63FF),
                              onTap: () {
                                _removeOverlay();
                                final s = View.of(context).physicalSize /
                                    View.of(context).devicePixelRatio;
                                final center = _globalToCanvas(
                                    Offset(s.width / 2, s.height / 2), ctrl);
                                provider.addNodeAtCenter(center - const Offset(80, 21));
                              },
                            ),
                            _ToolBarBtn(
                              icon: Icons.zoom_in_rounded,
                              label: '$_scalePercent%',
                              color: const Color(0xFFFFB347),
                              onTap: _showScaleInputDialog,
                            ),
                          ],
                        ),
                      ),
                    ),
                    GestureDetector(
                      onTap: () => setState(() => _bottomBarOpen = false),
                      child: Container(
                        width: 22,
                        height: 22,
                        margin: const EdgeInsets.only(right: 6),
                        decoration: BoxDecoration(
                          color: const Color(0xFF1A1A2E).withValues(alpha: 0.9),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: Colors.white.withValues(alpha: 0.1)),
                        ),
                        child: const Icon(Icons.chevron_right_rounded,
                            color: Colors.white30, size: 14),
                      ),
                    ),
                  ],
                )
              // 閉じた状態: 小さな開くボタンのみ
              : Align(
                  alignment: Alignment.centerRight,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 16),
                    child: GestureDetector(
                      onTap: () => setState(() => _bottomBarOpen = true),
                      child: Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: const Color(0xFF1A1A2E).withValues(alpha: 0.9),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                              color: Colors.white.withValues(alpha: 0.1)),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.3),
                              blurRadius: 8,
                            ),
                          ],
                        ),
                        child: const Icon(Icons.keyboard_arrow_up_rounded,
                            color: Colors.white54, size: 22),
                      ),
                    ),
                  ),
                ),
        ),
      ),
    );
  }

  // ─── AppBar ──────────────────────────────────────────────────────────────

  PreferredSizeWidget _buildAppBar(
      BuildContext context, MindMapProvider provider) {
    final isRangeMode = _rangeSelectMode;
    final hasRangeSelection = _rangeSelectedIds.isNotEmpty;

    return AppBar(
      backgroundColor: const Color(0xFF1A1A2E),
      elevation: 0,
      automaticallyImplyLeading:
          _moveModeNodeId == null && !isRangeMode,
      leading: _moveModeNodeId != null
          ? null
          : isRangeMode
              ? IconButton(
                  icon: const Icon(Icons.close, color: Colors.white70),
                  onPressed: () {
                    setState(() {
                      _rangeSelectMode = false;
                      _rangeSelectedIds.clear();
                      _rangeStart = null;
                      _rangeEnd = null;
                    });
                  },
                )
              : Builder(
                  builder: (ctx) => IconButton(
                    icon: const Icon(Icons.menu, color: Colors.white70),
                    onPressed: () => Scaffold.of(ctx).openDrawer(),
                  ),
                ),
      title: _moveModeNodeId != null
          ? const Row(children: [
              Icon(Icons.open_with_rounded,
                  color: Colors.orangeAccent, size: 18),
              SizedBox(width: 8),
              Text('ドラッグして移動・接続',
                  style: TextStyle(
                      color: Colors.orangeAccent,
                      fontSize: 15,
                      fontWeight: FontWeight.w600)),
            ])
          : isRangeMode
              ? Text(
                  hasRangeSelection
                      ? '${_rangeSelectedIds.length} 個選択中'
                      : '範囲を選択',
                  style: const TextStyle(
                      color: Color(0xFF4FC3F7),
                      fontSize: 15,
                      fontWeight: FontWeight.w600))
              : Text(provider.currentPage.name,
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 17,
                      fontWeight: FontWeight.bold),
                  overflow: TextOverflow.ellipsis),
      actions: [
        if (_moveModeNodeId != null)
          TextButton(
            onPressed: _resetInteractionState,
            child: const Text('完了',
                style: TextStyle(
                    color: Colors.orangeAccent,
                    fontSize: 15,
                    fontWeight: FontWeight.w600)),
          )
        else if (isRangeMode) ...[
          if (hasRangeSelection) ...[
            // ── 一括編集（色・サイズ）──
            IconButton(
              icon: const Icon(Icons.tune_rounded,
                  color: Color(0xFF4FC3F7)),
              tooltip: '一括編集（色・サイズ・フォント）',
              onPressed: () => _showBulkEditSheet(context, provider),
            ),
            // ── AI一括適用 ──
            if (_rangeSelectedIds.length >= 1)
              IconButton(
                icon: const Icon(Icons.auto_awesome_rounded,
                    color: Color(0xFFFFB347)),
                tooltip: 'AI一括適用（用語説明・子ノード生成）',
                onPressed: () => _showBulkAISheet(context, provider),
              ),
            // 横一列・縦一列（デスクトップのみ：モバイルはスペース節約）
            if (_isDesktop && _rangeSelectedIds.length >= 2)
              IconButton(
                icon: const Icon(Icons.align_vertical_center_rounded,
                    color: Color(0xFFBA68C8)),
                tooltip: '横一列に並べる',
                onPressed: () => _alignNodesHorizontally(provider),
              ),
            if (_isDesktop && _rangeSelectedIds.length >= 2)
              IconButton(
                icon: const Icon(Icons.align_horizontal_center_rounded,
                    color: Color(0xFFBA68C8)),
                tooltip: '縦一列に並べる',
                onPressed: () => _alignNodesVertically(provider),
              ),
            // 同ページに複製（Ctrl+C → Ctrl+V 相当）
            IconButton(
              icon: const Icon(Icons.content_copy_rounded,
                  color: Color(0xFF4FC3F7)),
              tooltip: '選択をコピー (Ctrl+C)',
              onPressed: () => _handleCopy(provider),
            ),
            IconButton(
              icon: const Icon(Icons.content_paste_rounded,
                  color: Color(0xFF43B97F)),
              tooltip: 'ペースト (Ctrl+V)',
              onPressed: () => _handlePaste(provider),
            ),
            IconButton(
              icon: const Icon(Icons.copy_rounded, color: Color(0xFF90CAF9)),
              tooltip: '他ページにコピー',
              onPressed: () =>
                  _showCopyToPageDialog(context, provider),
            ),
            IconButton(
              icon: const Icon(Icons.delete_outline,
                  color: Colors.redAccent),
              tooltip: '選択を削除 (Delete)',
              onPressed: () => _confirmDeleteSelected(context, provider),
            ),
            // グループ名を付ける
            IconButton(
              icon: const Icon(Icons.bookmark_add_rounded,
                  color: Color(0xFFFFB347)),
              tooltip: 'グループ化 (Ctrl+G)',
              onPressed: () => _showNameGroupDialog(context, provider),
            ),
          ],
          // 既存グループ呼び出しボタン
          if (provider.namedGroups.isNotEmpty)
            IconButton(
              icon: const Icon(Icons.bookmarks_rounded,
                  color: Color(0xFFFFB347)),
              tooltip: 'グループ一覧',
              onPressed: () => _showGroupListDialog(context, provider),
            ),
          TextButton(
            onPressed: () {
              setState(() {
                _rangeSelectMode = false;
                _rangeSelectedIds.clear();
                _rangeStart = null;
                _rangeEnd = null;
              });
            },
            child: const Text('完了',
                style: TextStyle(
                    color: Color(0xFF4FC3F7),
                    fontSize: 15,
                    fontWeight: FontWeight.w600)),
          ),
        ] else ...[
          if (!_isDesktop) ...[
            IconButton(
              icon: Icon(Icons.search_rounded,
                  color: _lockScale
                      ? const Color(0xFF4FC3F7)
                      : Colors.white30),
              tooltip: _lockScale ? '拡大率: 固定中' : '拡大率: フリー',
              onPressed: () => setState(() => _lockScale = !_lockScale),
            ),
            IconButton(
              icon: Icon(Icons.swap_horiz_rounded,
                  color: _lockH
                      ? const Color(0xFF4FC3F7)
                      : Colors.white30),
              tooltip: '横方向を固定',
              onPressed: () => setState(() => _lockH = !_lockH),
            ),
            IconButton(
              icon: Icon(Icons.swap_vert_rounded,
                  color: _lockV
                      ? const Color(0xFF4FC3F7)
                      : Colors.white30),
              tooltip: '縦方向を固定',
              onPressed: () => setState(() => _lockV = !_lockV),
            ),
            IconButton(
              icon: const Icon(Icons.add_box_outlined, color: Colors.white70),
              onPressed: () => _addPageDialog(context, provider),
            ),
          ],
          // 拡大率ボタン（50〜150%）
          GestureDetector(
            onTap: _showScaleInputDialog,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              margin: const EdgeInsets.only(right: 2),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.zoom_in_rounded, color: Colors.white54, size: 16),
                const SizedBox(width: 3),
                Text('$_scalePercent%',
                    style: const TextStyle(color: Colors.white70, fontSize: 12,
                        fontWeight: FontWeight.w600)),
              ]),
            ),
          ),
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert, color: Colors.white70),
            color: const Color(0xFF2A2A3E),
            onSelected: (v) {
              if (v == 'clear') _confirmClear(context, provider);
              if (v == 'rename') {
                _renamePageDialog(
                    context, provider, provider.currentPageIndex);
              }
              if (v == 'delete') _confirmDeletePage(context, provider);
              if (v == 'addPage') _addPageDialog(context, provider);
              if (v == 'lockH') setState(() => _lockH = !_lockH);
              if (v == 'lockV') setState(() => _lockV = !_lockV);
              if (v == 'sync') _showSyncDialog(context, provider);
              if (v == 'inquiry') _showInquiryDialog(context, provider);
              if (v == 'messaging') {
                showDialog(
                  context: context,
                  builder: (_) => MessagingDialog(provider: provider),
                );
              }
              if (v == 'autoLayout') {
                provider.autoLayoutTree();
                _centerOnRoot();
              }
              if (v == 'zoomIn') _applyScale((_scalePercent + 10).clamp(50, 150));
              if (v == 'zoomOut') _applyScale((_scalePercent - 10).clamp(50, 150));
              if (v == 'goRef') _centerOnRoot();
              if (v == 'setRef') {
                setState(() => _settingRefMode = true);
              }
              if (v == 'snapToggle') {
                provider.setSnapEnabled(!provider.snapEnabled);
              }
              if (v == 'autoDeleteToggle') {
                provider.setAutoDeleteWatched(!provider.autoDeleteWatched);
              }
              if (v == 'shortcuts') {
                _showShortcutsDialog(context);
              }
            },
            itemBuilder: (_) => [
              const PopupMenuItem(
                  value: 'addPage',
                  child: Row(children: [
                    Icon(Icons.add_box_outlined, color: Colors.white54, size: 18),
                    SizedBox(width: 8),
                    Text('ページを追加', style: TextStyle(color: Colors.white)),
                  ])),
              const PopupMenuItem(
                  value: 'rename',
                  child: Text('ページ名を変更',
                      style: TextStyle(color: Colors.white))),
              const PopupMenuItem(
                  value: 'clear',
                  child: Text('このページをリセット',
                      style: TextStyle(color: Colors.white))),
              const PopupMenuItem(
                  value: 'delete',
                  child: Text('このページを削除',
                      style: TextStyle(color: Colors.redAccent))),
              if (!_isDesktop) ...[
                const PopupMenuDivider(),
                const PopupMenuItem(
                    value: 'goRef',
                    child: Row(children: [
                      Icon(Icons.my_location_rounded, color: Colors.white54, size: 18),
                      SizedBox(width: 8),
                      Text('基準位置へ移動', style: TextStyle(color: Colors.white)),
                    ])),
                const PopupMenuItem(
                    value: 'setRef',
                    child: Row(children: [
                      Icon(Icons.add_location_alt_rounded, color: Color(0xFF43B97F), size: 18),
                      SizedBox(width: 8),
                      Text('基準位置を設定', style: TextStyle(color: Colors.white)),
                    ])),
                const PopupMenuDivider(),
                const PopupMenuItem(
                    value: 'autoLayout',
                    child: Row(children: [
                      Icon(Icons.auto_fix_high_rounded, color: Color(0xFFBA68C8), size: 18),
                      SizedBox(width: 8),
                      Text('ノードを整列', style: TextStyle(color: Colors.white)),
                    ])),
              ],
              const PopupMenuDivider(),
              PopupMenuItem(
                  value: 'snapToggle',
                  child: Row(children: [
                    Icon(
                      provider.snapEnabled
                          ? Icons.grid_on_rounded
                          : Icons.grid_off_rounded,
                      color: provider.snapEnabled
                          ? const Color(0xFF4FC3F7)
                          : Colors.white54,
                      size: 18,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      provider.snapEnabled ? '配置候補: ON' : '配置候補: OFF',
                      style: const TextStyle(color: Colors.white),
                    ),
                  ])),
              PopupMenuItem(
                  value: 'autoDeleteToggle',
                  child: Row(children: [
                    Icon(
                      provider.autoDeleteWatched
                          ? Icons.auto_delete_rounded
                          : Icons.auto_delete_outlined,
                      color: provider.autoDeleteWatched
                          ? const Color(0xFF43B97F)
                          : Colors.white54,
                      size: 18,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '視聴済み自動削除: ${provider.autoDeleteWatched ? 'ON' : 'OFF'}',
                      style: const TextStyle(color: Colors.white),
                    ),
                  ])),
              const PopupMenuDivider(),
              if (_isDesktop)
                const PopupMenuItem(
                    value: 'shortcuts',
                    child: Row(children: [
                      Icon(Icons.keyboard_rounded,
                          color: Color(0xFF4FC3F7), size: 18),
                      SizedBox(width: 8),
                      Text('ショートカット一覧',
                          style: TextStyle(color: Colors.white)),
                    ])),
              if (_isDesktop)
                const PopupMenuDivider(),
              PopupMenuItem(
                  value: 'sync',
                  child: Row(children: [
                    Icon(provider.isSyncEnabled
                            ? Icons.cloud_done_rounded
                            : Icons.cloud_off_rounded,
                        color: provider.isSyncEnabled
                            ? const Color(0xFF43B97F)
                            : Colors.white54,
                        size: 18),
                    const SizedBox(width: 8),
                    Text(
                      provider.isSyncEnabled
                          ? 'クラウド同期: ${provider.currentGroupId}'
                          : 'クラウド同期',
                      style: const TextStyle(color: Colors.white),
                    ),
                  ])),
              // ── 問い合わせ（常時表示）──
              const PopupMenuDivider(),
              PopupMenuItem(
                value: 'messaging',
                child: Row(children: const [
                  Icon(Icons.chat_bubble_rounded,
                      color: Color(0xFFBA68C8), size: 18),
                  SizedBox(width: 8),
                  Text('メッセージ',
                      style: TextStyle(color: Colors.white)),
                ])),
              PopupMenuItem(
                value: 'inquiry',
                child: Row(children: const [
                  Icon(Icons.email_rounded,
                      color: Color(0xFF4FC3F7), size: 18),
                  SizedBox(width: 8),
                  Text('お問い合わせ',
                      style: TextStyle(color: Colors.white)),
                ])),
            ],
          ),
        ],
      ],
    );
  }

  // ─── Drawer ──────────────────────────────────────────────────────────────

  Widget _buildDrawer(BuildContext context, MindMapProvider provider) {
    return Drawer(
      backgroundColor: const Color(0xFF13132A),
      child: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 8, 8),
            child: Row(children: [
              const Icon(Icons.map_outlined, color: Colors.white54, size: 18),
              const SizedBox(width: 10),
              const Expanded(
                  child: Text('マップ一覧',
                      style: TextStyle(
                          color: Colors.white70,
                          fontSize: 13,
                          fontWeight: FontWeight.w600))),
              if (_isDesktop)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.07),
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: Colors.white12),
                  ),
                  child: const Text('Ctrl+Shift+E',
                      style: TextStyle(
                          color: Colors.white38,
                          fontSize: 9,
                          fontWeight: FontWeight.w600)),
                ),
              const SizedBox(width: 4),
              IconButton(
                icon: const Icon(Icons.add, color: Colors.white54),
                onPressed: () {
                  Navigator.pop(context);
                  _addPageDialog(context, provider);
                },
              ),
            ]),
          ),
          const Divider(color: Colors.white10, height: 1),
          Expanded(
            child: ReorderableListView.builder(
              padding: const EdgeInsets.symmetric(vertical: 6),
              buildDefaultDragHandles: false,
              itemCount: provider.pages.length,
              onReorder: (oldIndex, newIndex) {
                provider.reorderPages(oldIndex, newIndex);
              },
              proxyDecorator: (child, index, animation) {
                return Material(
                  color: Colors.transparent,
                  elevation: 6,
                  child: child,
                );
              },
              itemBuilder: (_, i) {
                final isActive = i == provider.currentPageIndex;
                final page = provider.pages[i];
                final sizeBytes = provider.calculatePageSizeBytes(page);
                final shortcutLabel = (_isDesktop && i < 9) ? 'Ctrl+${i + 1}' : null;
                return _DrawerTile(
                  key: ValueKey(page.id),
                  index: i,
                  page: page,
                  isActive: isActive,
                  isAutoSync: provider.isPageAutoSync(page.id),
                  sizeText: MindMapProvider.formatBytes(sizeBytes),
                  shortcutLabel: shortcutLabel,
                  onToggleAutoSync: provider.isSyncEnabled
                      ? () => provider.setPageAutoSync(
                          page.id, !provider.isPageAutoSync(page.id))
                      : null,
                  onTap: () {
                    Navigator.pop(context);
                    provider.switchPage(i);
                    WidgetsBinding.instance
                        .addPostFrameCallback((_) => _centerOnRoot());
                  },
                  onRename: () {
                    Navigator.pop(context);
                    _renamePageDialog(context, provider, i);
                  },
                  onDelete: provider.pages.length > 1
                      ? () {
                          Navigator.pop(context);
                          _confirmDeletePageAt(context, provider, i);
                        }
                      : null,
                );
              },
            ),
          ),
          const SizedBox(height: 8),
        ]),
      ),
    );
  }

  // ─── 移動中ノードの仮位置マップ（接続線アニメーション用） ──────────────────
  Map<String, MindMapNode> _movingNodes(Map<String, MindMapNode> base) {
    final copy = Map<String, MindMapNode>.of(base);
    // 単体ドラッグ
    if (_moveModeNodeId != null && _movingPos != null) {
      final node = copy[_moveModeNodeId];
      if (node != null) {
        copy[_moveModeNodeId!] = node.copyWith(position: _movingPos);
      }
    }
    // 範囲ドラッグ
    if (_rangeDragging && _rangeDragDelta != Offset.zero) {
      for (final id in _rangeSelectedIds) {
        final node = copy[id];
        if (node != null) {
          copy[id] = node.copyWith(
            position: Offset(
              (node.position.dx + _rangeDragDelta.dx)
                  .clamp(0.0, 20000.0),
              (node.position.dy + _rangeDragDelta.dy)
                  .clamp(0.0, 20000.0),
            ),
          );
        }
      }
    }
    return copy;
  }

    // ─── キャンバス ───────────────────────────────────────────────────────────

  Widget _buildCanvas(BuildContext context, MindMapProvider provider,
      TransformationController ctrl) {
    final allNodes = provider.nodes;
    final allConnections = provider.connections;
    final isMoveMode = _moveModeNodeId != null;
    final isRangeMode = _rangeSelectMode;

    // 折りたたみで非表示にするノード
    final hidden = provider.hiddenNodeIds;
    final nodes = Map<String, MindMapNode>.fromEntries(
        allNodes.entries.where((e) => !hidden.contains(e.key)));
    final connections = allConnections
        .where((c) => !hidden.contains(c.fromId) && !hidden.contains(c.toId))
        .toList();

    return InteractiveViewer.builder(
      transformationController: ctrl,
      boundaryMargin: const EdgeInsets.all(200),
      minScale: 0.15,
      maxScale: 3.0,
      panEnabled: !_pauseViewer && !isRangeMode,
      scaleEnabled: !_pauseViewer && !isRangeMode && !_effectiveLockScale,
      builder: (BuildContext context, Quad viewport) {
        return GestureDetector(
          behavior: (isRangeMode || _canvasLongPressActive)
              ? HitTestBehavior.opaque
              : HitTestBehavior.translucent,
          // 範囲選択中の空エリアタップで解除（onPanStartとの競合を補完）
          onTap: isRangeMode && !_rangeDragging && !_canvasLongPressActive
              ? () {
                  if (_suppressNextRangeDeselect) {
                    setState(() => _suppressNextRangeDeselect = false);
                    return;
                  }
                  setState(() {
                    _rangeSelectMode = false;
                    _rangeSelectedIds.clear();
                    _rangeStart = null;
                    _rangeEnd = null;
                  });
                }
              : null,
          // ── PC版：何もない場所を長押しドラッグ → 範囲選択 ──────────────────
          onLongPressStart: _isDesktop && !isRangeMode && !isMoveMode
              ? (details) {
                  final canvasPos =
                      _globalToCanvas(details.globalPosition, ctrl);
                  // ノードの上ではない場合のみ範囲選択開始
                  bool onNode = false;
                  for (final n in nodes.values) {
                    final r = Rect.fromLTWH(
                        n.position.dx, n.position.dy, n.width, n.visualHeight);
                    if (r.contains(canvasPos)) { onNode = true; break; }
                  }
                  if (!onNode) {
                    setState(() {
                      _canvasLongPressActive = true;
                      _canvasLongPressStart = canvasPos;
                      _rangeSelectMode = true;
                      _rangeSelectedIds.clear();
                      _rangeStart = canvasPos;
                      _rangeEnd = canvasPos;
                    });
                  }
                }
              : null,
          onLongPressMoveUpdate: _isDesktop && _canvasLongPressActive
              ? (details) {
                  final canvasPos =
                      _globalToCanvas(details.globalPosition, ctrl);
                  setState(() {
                    _rangeEnd = canvasPos;
                  });
                }
              : null,
          onLongPressEnd: _isDesktop && _canvasLongPressActive
              ? (_) {
                  // 範囲選択確定
                  if (_rangeStart != null && _rangeEnd != null) {
                    final rect = Rect.fromPoints(_rangeStart!, _rangeEnd!);
                    for (final node in nodes.values) {
                      final nodeRect = Rect.fromLTWH(node.position.dx,
                          node.position.dy, node.width, node.visualHeight);
                      if (rect.overlaps(nodeRect)) {
                        _rangeSelectedIds.add(node.id);
                      }
                    }
                  }
                  final emptySelection = _rangeSelectedIds.isEmpty;
                  setState(() {
                    _canvasLongPressActive = false;
                    _canvasLongPressStart = null;
                    _rangeStart = null;
                    _rangeEnd = null;
                    if (emptySelection) _rangeSelectMode = false;
                  });
                }
              : null,
          onPanStart: isRangeMode && !_rangeDragging && !_canvasLongPressActive
              ? (details) {
                  final canvasPos =
                      _globalToCanvas(details.globalPosition, ctrl);
                  // 選択済みノード上なら何もしない（Listenerがドラッグ処理する）
                  if (_rangeSelectedIds.isNotEmpty) {
                    for (final id in _rangeSelectedIds) {
                      final n = nodes[id];
                      if (n == null) continue;
                      final r = Rect.fromLTWH(
                          n.position.dx, n.position.dy, n.width, n.visualHeight);
                      if (r.contains(canvasPos)) return;
                    }
                  }
                  // それ以外→範囲選択矩形
                  setState(() {
                    _rangeStart = canvasPos;
                    _rangeEnd = canvasPos;
                  });
                }
              : null,
          onPanUpdate: isRangeMode && !_rangeDragging
              ? (details) {
                  final canvasPos =
                      _globalToCanvas(details.globalPosition, ctrl);
                  if (_rangeStart != null) {
                    setState(() {
                      _rangeEnd = canvasPos;
                    });
                  }
                }
              : null,
          onPanEnd: isRangeMode && !_rangeDragging
              ? (_) {
                  // 範囲選択確定
                  if (_rangeStart != null && _rangeEnd != null) {
                    final rect = Rect.fromPoints(_rangeStart!, _rangeEnd!);
                    for (final node in nodes.values) {
                      final nodeRect = Rect.fromLTWH(node.position.dx,
                          node.position.dy, node.width, node.visualHeight);
                      if (rect.overlaps(nodeRect)) {
                        _rangeSelectedIds.add(node.id);
                      }
                    }
                  }
                  final emptySelection = _rangeSelectedIds.isEmpty;
                  setState(() {
                    _rangeStart = null;
                    _rangeEnd = null;
                    if (emptySelection) _rangeSelectMode = false;
                  });
                }
              : null,
          child: Builder(
            builder: (context) {
            final canvasSize = computeCanvasSize(nodes);
            return SizedBox(
            width: canvasSize,
            height: canvasSize,
            child: Stack(
              key: _canvasKey,
              clipBehavior: Clip.none,
              children: [
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: isRangeMode
                        ? () {
                            // 直前のオーバーレイ閉じクリックはカウントしない
                            if (_suppressNextRangeDeselect) {
                              setState(() => _suppressNextRangeDeselect = false);
                              return;
                            }
                            setState(() {
                              _rangeSelectMode = false;
                              _rangeSelectedIds.clear();
                              _rangeStart = null;
                              _rangeEnd = null;
                            });
                          }
                        : _resetInteractionState,
                    onSecondaryTapUp: _isDesktop && !isRangeMode
                        ? (details) => _showCanvasContextMenu(
                            details.globalPosition, ctrl, provider)
                        : null,
                    child: const SizedBox.expand(),
                  ),
                ),

                RepaintBoundary(
                  child: CustomPaint(
                    size: Size(canvasSize, canvasSize),
                    painter: _GridPainter(
                      isDesktop: !kIsWeb &&
                          (Platform.isWindows ||
                              Platform.isMacOS ||
                              Platform.isLinux),
                    ),
                  ),
                ),
                // ── グループ背景（付箋風にノードの後ろに表示）──
                if (provider.namedGroups.isNotEmpty) ...[
                  Builder(builder: (_) {
                    final co = _groupColorOverrides(provider);
                    final fs = _groupFontSizeOverrides(provider);
                    final ff = _groupFontFamilyOverrides(provider);
                    final pd = _groupPaddingOverrides(provider);
                    return CustomPaint(
                      size: Size(canvasSize, canvasSize),
                      painter: _GroupBackgroundPainter(
                        groups: provider.namedGroups,
                        nodes: nodes,
                        colorOverrides: co,
                        fontSizeOverrides: fs,
                        fontFamilyOverrides: ff,
                        paddingOverrides: pd,
                      ),
                    );
                  }),
                  // ── グループラベルのタップ領域 ──
                  ..._buildGroupLabelTaps(provider, nodes, ctrl),
                  // ── グループ枠の拡張ハンドル ──
                  ..._buildGroupResizeHandles(provider, nodes, ctrl),
                ],
                CustomPaint(
                  size: Size(canvasSize, canvasSize),
                  painter: ConnectionPainter(
                      nodes: _movingNodes(nodes),
                      connections: connections,
                      selectedConnections: _selectedConnections),
                ),

                // 接続線のタップ判定レイヤー（ノードの下）
                if (!isMoveMode && !isRangeMode)
                  Positioned.fill(
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onTapUp: (details) {
                        // 基準位置設定モード
                        if (_settingRefMode) {
                          final canvasPos = _globalToCanvas(details.globalPosition, ctrl);
                          final pageId = provider.currentPage.id;
                          setState(() {
                            _referencePos = canvasPos;
                            _pageReferencePositions[pageId] = canvasPos;
                            _showRefMarker = true;
                            _settingRefMode = false;
                          });
                          _saveReferencePositions();
                          Future.delayed(const Duration(seconds: 3), () {
                            if (mounted) setState(() => _showRefMarker = false);
                          });
                          return;
                        }
                        _onConnectionTap(
                            details.globalPosition, ctrl, provider);
                      },
                      onSecondaryTapUp: _isDesktop
                          ? (details) => _showCanvasContextMenu(
                              details.globalPosition, ctrl, provider)
                          : null,
                    ),
                  ),

                // ── グループ領域のダブルタップ領域（ノードより下に配置）──
                if (provider.namedGroups.isNotEmpty)
                  ..._buildGroupAreaTaps(provider, nodes, ctrl),

                ...nodes.values.map((node) {
                  final isMove = _moveModeNodeId == node.id;
                  final isRangeSelected =
                      _rangeSelectedIds.contains(node.id);
                  AnchorDirection? highlight;
                  if (_currentSnap != null &&
                      _currentSnap!.nodeId == node.id) {
                    highlight = _currentSnap!.toAnchor;
                  }
                  // 範囲ドラッグ時のポジション
                  Offset? posOverride;
                  bool dragging = false;
                  if (isMove && _movingPos != null) {
                    posOverride = _movingPos;
                    dragging = true;
                  } else if (_rangeDragging && isRangeSelected) {
                    posOverride = Offset(
                      (node.position.dx + _rangeDragDelta.dx)
                          .clamp(0.0, 20000.0),
                      (node.position.dy + _rangeDragDelta.dy)
                          .clamp(0.0, 20000.0),
                    );
                    dragging = true;
                  }
                  return NodeWidget(
                    key: ValueKey(node.id),
                    node: node,
                    isSelected: _actionNodeId == node.id ||
                        isMove ||
                        isRangeSelected,
                    isSearchHit: _searchResultIds.contains(node.id),
                    isCurrentSearchResult: _searchResultIds.isNotEmpty &&
                        _searchResultIndex < _searchResultIds.length &&
                        _searchResultIds[_searchResultIndex] == node.id,
                    positionOverride: posOverride,
                    forceDragging: dragging,
                    highlightAnchor: highlight,
                    currentSnap: isMove ? _currentSnap : null,
                    onTap: isRangeMode
                        ? () {
                            setState(() {
                              if (isRangeSelected) {
                                _rangeSelectedIds.remove(node.id);
                              } else {
                                _rangeSelectedIds.add(node.id);
                              }
                            });
                          }
                        : isMoveMode
                            ? () => _resetInteractionState()
                            : () {
                                // Ctrl+クリックで複数選択
                                if (_isDesktop &&
                                    (HardwareKeyboard.instance.isControlPressed ||
                                     HardwareKeyboard.instance.isMetaPressed)) {
                                  setState(() {
                                    _rangeSelectMode = true;
                                    if (_rangeSelectedIds.contains(node.id)) {
                                      _rangeSelectedIds.remove(node.id);
                                      if (_rangeSelectedIds.isEmpty) {
                                        _rangeSelectMode = false;
                                      }
                                    } else {
                                      _rangeSelectedIds.add(node.id);
                                    }
                                  });
                                  _removeOverlay();
                                  return;
                                }
                                if (_playlistLoadMoreInfo.containsKey(node.id)) {
                                  _handleLoadMoreNodeTap(node.id, provider);
                                  return;
                                }
                                setState(
                                    () => _selectedConnections.clear());
                                _showActionButtons(node.id, ctrl);
                              },
                    onDoubleTap: (isMoveMode || isRangeMode)
                        ? null
                        : () => _startInlineTitleEdit(context, node),
                    onLongPressStart:
                        (isMoveMode && !isMove)
                            ? null
                            : isRangeMode
                                ? (isRangeSelected && _rangeSelectedIds.length > 1
                                    ? (globalPos) {
                                        // 範囲選択のグループドラッグ開始
                                        final canvasPos = _globalToCanvas(globalPos, ctrl);
                                        HapticFeedback.mediumImpact();
                                        setState(() {
                                          _rangeDragging = true;
                                          _rangeDragAnchor = canvasPos;
                                          _rangeDragDelta = Offset.zero;
                                        });
                                        // エッジスクロール開始
                                        _lastDragGlobalPos = globalPos;
                                        _edgeScrollCtrl = ctrl;
                                        _startEdgeScrollTimer();
                                      }
                                    : null)
                                : (globalPos) => _onLongPressNodeStart(
                                    node.id, globalPos, ctrl),
                    onLongPressMoveUpdate:
                        isRangeMode
                            ? (_rangeDragging
                                ? (globalPos) {
                                    final canvasPos = _globalToCanvas(globalPos, ctrl);
                                    if (_rangeDragAnchor != null) {
                                      setState(() {
                                        _rangeDragDelta = canvasPos - _rangeDragAnchor!;
                                      });
                                    }
                                    // エッジスクロール更新
                                    _autoScrollIfNeeded(globalPos, ctrl);
                                  }
                                : null)
                            : (globalPos) =>
                                _onLongPressNodeMove(globalPos, ctrl),
                    onLongPressEnd:
                        isRangeMode
                            ? (_rangeDragging
                                ? () {
                                    // グループドラッグ確定
                                    _stopEdgeScroll();
                                    provider.moveNodes(
                                        Set.of(_rangeSelectedIds), _rangeDragDelta);
                                    setState(() {
                                      _rangeDragging = false;
                                      _rangeDragAnchor = null;
                                      _rangeDragDelta = Offset.zero;
                                    });
                                  }
                                : null)
                            : _onLongPressNodeEnd,
                    onThumbnailTap: _nodeHasLink(node)
                        ? () => _openNodeLink(node)
                        : null,
                    onAttachmentTap: (node.attachmentPath ?? '').isNotEmpty
                        ? () => _openAttachment(node.attachmentPath!)
                        : null,
                    onRightClick: _isDesktop
                        ? (globalPos) =>
                            _showNodeContextMenu(node.id, globalPos, ctrl)
                        : null,
                    defaultTitleFontSize: provider.defaultTitleFontSize,
                    defaultMemoFontSize: provider.defaultMemoFontSize,
                    uploadProgress: provider.getUploadProgress(node.id),
                    showResizeHandles: _actionNodeId == node.id,
                    onSizeChanged: (w, h, dx, dy) {
                      provider.updateNodeSize(node.id, w, h);
                      if (dx != 0 || dy != 0) {
                        final cur = provider.nodes[node.id];
                        if (cur != null) {
                          provider.updateNodePosition(node.id, Offset(
                            (cur.position.dx + dx).clamp(0.0, 20000.0),
                            (cur.position.dy + dy).clamp(0.0, 20000.0),
                          ));
                        }
                      }
                    },
                  );
                }),

                // ── グループ非メンバー表示（ノードの上に描画）──
                if (provider.namedGroups.isNotEmpty)
                  IgnorePointer(
                    child: Builder(builder: (_) {
                      final co = _groupColorOverrides(provider);
                      return CustomPaint(
                        size: Size(canvasSize, canvasSize),
                        painter: _GroupForegroundPainter(
                          groups: provider.namedGroups,
                          nodes: nodes,
                          colorOverrides: co,
                        ),
                      );
                    }),
                  ),

                // 範囲選択矩形の描画
                if (_rangeStart != null && _rangeEnd != null)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: CustomPaint(
                        painter: _RangeSelectionPainter(
                          start: _rangeStart!,
                          end: _rangeEnd!,
                        ),
                      ),
                    ),
                  ),

                // 兄弟スナップガイド
                if (_siblingGuidePos != null && _moveModeNodeId != null)
                  Positioned(
                    left: _siblingGuidePos!.dx - 2,
                    top: _siblingGuidePos!.dy - 2,
                    child: IgnorePointer(
                      child: Container(
                        width: 144,
                        height: 60,
                        decoration: BoxDecoration(
                          border: Border.all(
                              color: const Color(0xFF4FC3F7).withValues(alpha: 0.7),
                              width: 2),
                          borderRadius: BorderRadius.circular(18),
                          color: const Color(0xFF4FC3F7).withValues(alpha: 0.08),
                        ),
                        child: const Center(
                          child: Text('ここに配置',
                              style: TextStyle(
                                  color: Color(0xFF4FC3F7),
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600)),
                        ),
                      ),
                    ),
                  ),

                // 基準位置マーカー（設定直後の一時表示）
                if (_showRefMarker)
                  Builder(builder: (_) {
                    final pid = provider.currentPage.id;
                    final pos = _pageReferencePositions[pid] ?? _referencePos;
                    return Positioned(
                      left: pos.dx - 18,
                      top: pos.dy - 18,
                      child: IgnorePointer(
                      child: AnimatedOpacity(
                        opacity: 1.0,
                        duration: const Duration(milliseconds: 300),
                        child: Container(
                          width: 36,
                          height: 36,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: const Color(0xFF43B97F).withValues(alpha: 0.2),
                            border: Border.all(color: const Color(0xFF43B97F), width: 2.5),
                            boxShadow: [
                              BoxShadow(
                                color: const Color(0xFF43B97F).withValues(alpha: 0.4),
                                blurRadius: 16,
                                spreadRadius: 4,
                              ),
                            ],
                          ),
                          child: const Icon(Icons.close_rounded,
                              color: Color(0xFF43B97F), size: 22),
                        ),
                      ),
                    ),
                  );
                  }),
              ],
            ),
          );
          },
          ),
        );
      },
    );
  }

  bool _nodeHasLink(MindMapNode node) {
    return (node.youtubeUrl ?? '').isNotEmpty ||
        (node.linkUrl ?? '').isNotEmpty ||
        (node.videoStorageUrl ?? '').isNotEmpty;
  }

  String _nodeGetLink(MindMapNode node) {
    if ((node.linkUrl ?? '').isNotEmpty) return node.linkUrl!;
    // ローカル動画ファイルの場合、Storage URLがあればそちらを優先
    if ((node.videoStorageUrl ?? '').isNotEmpty) {
      return node.videoStorageUrl!;
    }
    return node.youtubeUrl ?? '';
  }

  // ─── FAB — 廃止: _buildBottomToolBar に統合 ─────────────────────────────

  // ─── リンクノード追加（キャンバス右クリック・下部ツールバー共通） ─────────────

  void _addLinkNodeFromCanvas(BuildContext ctx, MindMapProvider provider,
      TransformationController ctrl, Offset globalPos) {
    final urlCtrl = TextEditingController();
    void doAdd(BuildContext dctx) {
      final url = urlCtrl.text.trim();
      if (url.isEmpty) return;
      Navigator.pop(dctx);
      final canvasPos = _globalToCanvas(globalPos, ctrl);
      provider.addNodeAtCenter(canvasPos - const Offset(80, 21));
      final nodeId = provider.selectedNodeId;
      if (nodeId != null) {
        final playlistId = _extractPlaylistId(url);
        if (playlistId != null) {
          final node = provider.nodes[nodeId];
          if (node != null) {
            _loadPlaylistVideos(playlistId, node, provider);
          }
          return;
        }
        final channelInfo = _extractChannelInfo(url);
        if (channelInfo != null) {
          final node = provider.nodes[nodeId];
          if (node != null) {
            _pickChannelMode().then((mode) {
              if (mode == null) return;
              provider.setChannelMode(mode);
              _loadPlaylistVideos(channelInfo.$1, node, provider,
                  customUrl: channelInfo.$2,
                  isChannel: true,
                  channelMode: mode);
            });
          }
          return;
        }
        final videoId = NodeWidget.extractVideoId(url);
        if (videoId != null) {
          provider.updateNodeYoutube(nodeId, url);
          provider.updateNodeLink(nodeId, '');
          _fetchYoutubeTitle(videoId, nodeId, provider, force: true);
        } else if (NodeWidget.isMp4Url(url)) {
          provider.updateNodeYoutube(nodeId, url);
          provider.updateNodeLink(nodeId, '');
          provider.generateVideoThumbnail(nodeId);
        } else {
          provider.updateNodeLink(nodeId, url);
          provider.updateNodeYoutube(nodeId, '');
        }
      }
    }
    showDialog(
      context: ctx,
      builder: (dctx) => AlertDialog(
        backgroundColor: const Color(0xFF2A2A3E),
        title: Row(children: [
          Container(
            width: 28, height: 28,
            decoration: const BoxDecoration(
                color: Color(0xFF4FC3F7), shape: BoxShape.circle),
            child: const Icon(Icons.link_rounded,
                color: Colors.white, size: 18)),
          const SizedBox(width: 10),
          const Text('リンクノードを追加',
              style: TextStyle(color: Colors.white, fontSize: 14)),
        ]),
        content: TextField(
          controller: urlCtrl,
          autofocus: true,
          keyboardType: TextInputType.url,
          style: const TextStyle(color: Colors.white, fontSize: 14),
          decoration: InputDecoration(
            filled: true,
            fillColor: Colors.white.withValues(alpha: 0.07),
            hintText: 'https://...',
            hintStyle: const TextStyle(color: Colors.white38, fontSize: 13),
            border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none),
            prefixIcon: const Icon(Icons.link_rounded,
                color: Colors.white38, size: 18),
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          ),
          onSubmitted: (_) => doAdd(dctx),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dctx),
              child: const Text('キャンセル',
                  style: TextStyle(color: Colors.white54))),
          ElevatedButton(
            onPressed: () => doAdd(dctx),
            style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF4FC3F7)),
            child: const Text('追加'),
          ),
        ],
      ),
    );
  }

  // ─── テキストメモ生成ダイアログ ─────────────────────────────────────────────

  void _showMemoCreateDialog(BuildContext ctx, MindMapProvider provider,
      TransformationController ctrl) {
    final memoCtrl = TextEditingController();
    showDialog(
      context: ctx,
      builder: (dctx) => AlertDialog(
        backgroundColor: const Color(0xFF2A2A3E),
        title: Row(children: [
          Container(
              width: 28, height: 28,
              decoration: const BoxDecoration(
                  color: Color(0xFF43B97F), shape: BoxShape.circle),
              child: const Icon(Icons.note_add_rounded,
                  color: Colors.white, size: 18)),
          const SizedBox(width: 10),
          const Text('テキストメモを生成',
              style: TextStyle(color: Colors.white, fontSize: 15)),
        ]),
        content: SizedBox(
          height: 200,
          child: TextField(
            controller: memoCtrl,
            autofocus: true,
            maxLines: null,
            expands: true,
            textAlignVertical: TextAlignVertical.top,
            style: const TextStyle(color: Colors.white, fontSize: 14),
            decoration: InputDecoration(
              filled: true,
              fillColor: Colors.white.withValues(alpha: 0.07),
              hintText: 'メモを入力...',
              hintStyle: const TextStyle(color: Colors.white38, fontSize: 13),
              border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none),
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            ),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dctx),
              child: const Text('キャンセル',
                  style: TextStyle(color: Colors.white54))),
          ElevatedButton(
            onPressed: () {
              final text = memoCtrl.text.trim();
              if (text.isEmpty) return;
              Navigator.pop(dctx);
              final s = View.of(context).physicalSize /
                  View.of(context).devicePixelRatio;
              final center =
                  _globalToCanvas(Offset(s.width / 2, s.height / 2), ctrl);
              provider.addMemoNode(center - const Offset(90, 21), text);
            },
            style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF43B97F)),
            child: const Text('生成'),
          ),
        ],
      ),
    );
  }

  // ─── ドラッグ＆ドロップでファイル添付 ────────────────────────────────────────

  Future<void> _handleDroppedFiles(List<dynamic> files,
      MindMapProvider provider, TransformationController ctrl) async {
    final appDir = await getApplicationDocumentsDirectory();
    final attachDir = Directory('${appDir.path}/attachments');
    if (!await attachDir.exists()) {
      await attachDir.create(recursive: true);
    }
    // 画面中央をベースにノードを配置
    final s = View.of(context).physicalSize /
        View.of(context).devicePixelRatio;
    final baseCenter = _globalToCanvas(Offset(s.width / 2, s.height / 2), ctrl);
    double offsetY = 0;

    for (final xFile in files) {
      final path = xFile.path as String;
      final name = path.split('/').last.split('\\').last;
      final ext = name.split('.').last.toLowerCase();

      final destPath = '${attachDir.path}/$name';
      try {
        await File(path).copy(destPath);
      } catch (_) {
        continue;
      }
      final isImage = ext == 'jpg' || ext == 'jpeg' || ext == 'png';
      final isVideo = ext == 'mp4' || ext == 'mov' || ext == 'm4v';

      final pos = baseCenter + Offset(-80, -21 + offsetY);
      provider.addNodeAtCenter(pos);
      final nodeId = provider.selectedNodeId;
      if (nodeId != null) {
        if (isVideo) {
          provider.updateNodeTitle(
              nodeId, name.replaceAll(RegExp(r'\.[^.]+$'), ''));
          provider.updateNodeYoutube(nodeId, destPath);
          provider.updateNodeLink(nodeId, '');
          provider.updateNodeSize(nodeId, 180, 42);
          provider.generateVideoThumbnail(nodeId);
        } else {
          if (!isImage) {
            provider.updateNodeTitle(nodeId, name);
          }
          provider.updateNodeAttachment(nodeId, destPath, name);
          if (isImage) {
            provider.updateNodeSize(nodeId, 180, 42);
          }
        }
      }
      offsetY += 120;
    }
  }

  // ─── ファイル添付（jpg, png, pdf） ──────────────────────────────────────────

  Future<void> _pickAndAttachFile(BuildContext ctx, MindMapProvider provider,
      TransformationController ctrl) async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.any,
    );
    if (result == null || result.files.isEmpty) return;
    final file = result.files.first;
    if (file.path == null) return;

    // アプリのドキュメントディレクトリにコピー
    final appDir = await getApplicationDocumentsDirectory();
    final attachDir = Directory('${appDir.path}/attachments');
    if (!await attachDir.exists()) {
      await attachDir.create(recursive: true);
    }
    final destPath = '${attachDir.path}/${file.name}';
    await File(file.path!).copy(destPath);

    // 新しいノードを生成して添付
    final s = View.of(ctx).physicalSize /
        View.of(ctx).devicePixelRatio;
    final center = _globalToCanvas(Offset(s.width / 2, s.height / 2), ctrl);
    final ext = file.name.split('.').last.toLowerCase();
    final isImage = ext == 'jpg' || ext == 'jpeg' || ext == 'png';
    final isVideo = ext == 'mp4' || ext == 'mov' || ext == 'm4v';

    provider.addNodeAtCenter(center - const Offset(80, 21));
    final nodeId = provider.selectedNodeId;
    if (nodeId != null) {
      if (isVideo) {
        // 動画ファイル → youtubeUrlフィールドに保存してサムネイル表示
        provider.updateNodeTitle(nodeId, file.name.replaceAll(RegExp(r'\.[^.]+$'), ''));
        provider.updateNodeYoutube(nodeId, destPath);
        provider.updateNodeLink(nodeId, '');
        provider.updateNodeSize(nodeId, 180, 42);
        // サムネイル生成（バックグラウンド）
        provider.generateVideoThumbnail(nodeId);
      } else {
        if (!isImage) {
          provider.updateNodeTitle(nodeId, file.name);
        }
        provider.updateNodeAttachment(nodeId, destPath, file.name);
        if (isImage) {
          provider.updateNodeSize(nodeId, 180, 42);
        }
      }
    }
  }

  // ─── 添付ファイルを開く ────────────────────────────────────────────────────

  void _openAttachment(String path) {
    OpenFilex.open(path);
  }

  /// 既存ノードにファイルを添付
  Future<void> _attachFileToNode(BuildContext ctx, MindMapProvider provider,
      String nodeId) async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.any,
    );
    if (result == null || result.files.isEmpty) return;
    final file = result.files.first;
    if (file.path == null) return;

    final appDir = await getApplicationDocumentsDirectory();
    final attachDir = Directory('${appDir.path}/attachments');
    if (!await attachDir.exists()) {
      await attachDir.create(recursive: true);
    }
    final destPath = '${attachDir.path}/${file.name}';
    await File(file.path!).copy(destPath);

    final ext = file.name.split('.').last.toLowerCase();
    final isVideo = ext == 'mp4' || ext == 'mov' || ext == 'm4v';

    if (isVideo) {
      // 動画ファイル → youtubeUrlフィールドに保存してサムネイル+再生対応
      provider.updateNodeYoutube(nodeId, destPath);
      provider.updateNodeLink(nodeId, '');
      // サムネイル生成（バックグラウンド）
      provider.generateVideoThumbnail(nodeId);
    } else {
      provider.updateNodeAttachment(nodeId, destPath, file.name);
    }
  }

  // ─── ページダイアログ ─────────────────────────────────────────────────────

  void _addPageDialog(BuildContext context, MindMapProvider provider) {
    final ctrl = TextEditingController();
    void doCreate(BuildContext ctx) {
      final name = ctrl.text.trim();
      Navigator.pop(ctx);
      provider.addPage(name: name.isEmpty ? null : name);
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _centerOnRoot());
    }
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF2A2A3E),
        title:
            const Text('新しいページ', style: TextStyle(color: Colors.white)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          style: const TextStyle(color: Colors.white),
          decoration: const InputDecoration(
            hintText: 'ページ名',
            hintStyle: TextStyle(color: Colors.white38),
            enabledBorder: UnderlineInputBorder(
                borderSide: BorderSide(color: Colors.white24)),
            focusedBorder: UnderlineInputBorder(
                borderSide: BorderSide(color: Color(0xFF6C63FF))),
          ),
          onSubmitted: (_) => doCreate(ctx),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('キャンセル',
                  style: TextStyle(color: Colors.white54))),
          ElevatedButton(
            onPressed: () => doCreate(ctx),
            style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF6C63FF)),
            child: const Text('作成'),
          ),
        ],
      ),
    );
  }

  void _renamePageDialog(
      BuildContext context, MindMapProvider provider, int index) {
    final ctrl = TextEditingController(text: provider.pages[index].name);
    void doRename(BuildContext ctx) {
      final name = ctrl.text.trim();
      if (name.isNotEmpty) provider.renamePage(index, name);
      Navigator.pop(ctx);
    }
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF2A2A3E),
        title: const Text('ページ名を変更',
            style: TextStyle(color: Colors.white)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          style: const TextStyle(color: Colors.white),
          decoration: const InputDecoration(
            enabledBorder: UnderlineInputBorder(
                borderSide: BorderSide(color: Colors.white24)),
            focusedBorder: UnderlineInputBorder(
                borderSide: BorderSide(color: Color(0xFF6C63FF))),
          ),
          onSubmitted: (_) => doRename(ctx),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('キャンセル',
                  style: TextStyle(color: Colors.white54))),
          ElevatedButton(
            onPressed: () => doRename(ctx),
            style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF6C63FF)),
            child: const Text('変更'),
          ),
        ],
      ),
    );
  }

  // ─── グローバル文字サイズ設定ダイアログ（PC版右クリック） ────────────────────

  void _showGlobalFontSizeDialog(BuildContext ctx, MindMapProvider provider) {
    showDialog(
      context: ctx,
      builder: (dctx) => StatefulBuilder(
        builder: (sctx, setD) {
          double titleFs = provider.defaultTitleFontSize;
          double memoFs = provider.defaultMemoFontSize;
          return AlertDialog(
            backgroundColor: const Color(0xFF2A2A3E),
            title: Row(children: [
              Container(
                width: 28, height: 28,
                decoration: const BoxDecoration(
                    color: Color(0xFFFFB347), shape: BoxShape.circle),
                child: const Icon(Icons.text_fields_rounded,
                    color: Colors.white, size: 16),
              ),
              const SizedBox(width: 10),
              const Text('全体の文字サイズ設定',
                  style: TextStyle(color: Colors.white, fontSize: 14)),
            ]),
            content: StatefulBuilder(
              builder: (_, setSlider) => Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('タイトル',
                      style: TextStyle(color: Colors.white54, fontSize: 12)),
                  Row(children: [
                    const Icon(Icons.title_rounded,
                        color: Colors.white38, size: 16),
                    Expanded(
                      child: SliderTheme(
                        data: SliderThemeData(
                          trackHeight: 3,
                          thumbShape: const RoundSliderThumbShape(
                              enabledThumbRadius: 6),
                          activeTrackColor: const Color(0xFFFFB347),
                          inactiveTrackColor:
                              Colors.white.withValues(alpha: 0.1),
                          thumbColor: Colors.white,
                          overlayShape:
                              const RoundSliderOverlayShape(overlayRadius: 12),
                        ),
                        child: Slider(
                          value: titleFs,
                          min: 8,
                          max: 28,
                          onChanged: (v) {
                            setSlider(() => titleFs = v);
                            // リアルタイムでプレビュー反映
                            provider.setDefaultTitleFontSize(v);
                          },
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 32,
                      child: Text('${titleFs.round()}',
                          style: const TextStyle(
                              color: Color(0xFFFFB347), fontSize: 13,
                              fontWeight: FontWeight.bold)),
                    ),
                  ]),
                  const SizedBox(height: 12),
                  const Text('メモ',
                      style: TextStyle(color: Colors.white54, fontSize: 12)),
                  Row(children: [
                    const Icon(Icons.notes_rounded,
                        color: Colors.white38, size: 16),
                    Expanded(
                      child: SliderTheme(
                        data: SliderThemeData(
                          trackHeight: 3,
                          thumbShape: const RoundSliderThumbShape(
                              enabledThumbRadius: 6),
                          activeTrackColor: const Color(0xFF43B97F),
                          inactiveTrackColor:
                              Colors.white.withValues(alpha: 0.1),
                          thumbColor: Colors.white,
                          overlayShape:
                              const RoundSliderOverlayShape(overlayRadius: 12),
                        ),
                        child: Slider(
                          value: memoFs,
                          min: 6,
                          max: 22,
                          onChanged: (v) {
                            setSlider(() => memoFs = v);
                            // リアルタイムでプレビュー反映
                            provider.setDefaultMemoFontSize(v);
                          },
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 32,
                      child: Text('${memoFs.round()}',
                          style: const TextStyle(
                              color: Color(0xFF43B97F), fontSize: 13,
                              fontWeight: FontWeight.bold)),
                    ),
                  ]),
                  const SizedBox(height: 8),
                  const Text(
                    '※ 個別設定のないノードすべてに適用されます',
                    style: TextStyle(color: Colors.white30, fontSize: 10),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dctx),
                child: const Text('閉じる',
                    style: TextStyle(color: Colors.white54))),
            ],
          );
        },
      ),
    );
  }

  // ─── データ同期ダイアログ ─────────────────────────────────────────────────

  void _showSyncDialog(BuildContext ctx, MindMapProvider provider) {
    final codeCtrl = TextEditingController();
    showDialog(
      context: ctx,
      builder: (dctx) => StatefulBuilder(
        builder: (sctx, setD) => AlertDialog(
          backgroundColor: const Color(0xFF2A2A3E),
          title: Row(children: [
            Container(
              width: 28, height: 28,
              decoration: BoxDecoration(
                color: provider.isSyncEnabled
                    ? const Color(0xFF43B97F)
                    : Colors.white24,
                shape: BoxShape.circle,
              ),
              child: Icon(
                provider.isSyncEnabled ? Icons.cloud_done_rounded : Icons.cloud_off_rounded,
                color: Colors.white, size: 16,
              ),
            ),
            const SizedBox(width: 10),
            const Text('クラウド同期', style: TextStyle(color: Colors.white, fontSize: 15)),
          ]),
          content: SizedBox(
            width: 340,
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              // 現在の同期状態
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.05),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: provider.isSyncEnabled
                    ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Row(children: [
                          const Text('グループ参加中', style: TextStyle(
                              color: Color(0xFF43B97F), fontSize: 11, fontWeight: FontWeight.w600)),
                          const Spacer(),
                          // 現在のマップの自動同期ON/OFF
                          InkWell(
                            borderRadius: BorderRadius.circular(16),
                            onTap: () {
                              final pid = provider.pages[provider.currentPageIndex].id;
                              provider.setPageAutoSync(pid, !provider.isPageAutoSync(pid));
                              setD(() {});
                            },
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                              decoration: BoxDecoration(
                                color: provider.isPageAutoSync(provider.pages[provider.currentPageIndex].id)
                                    ? const Color(0xFF43B97F).withValues(alpha: 0.2)
                                    : Colors.white.withValues(alpha: 0.05),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Row(mainAxisSize: MainAxisSize.min, children: [
                                Icon(
                                  provider.isPageAutoSync(provider.pages[provider.currentPageIndex].id)
                                      ? Icons.sync_rounded
                                      : Icons.sync_disabled_rounded,
                                  color: provider.isPageAutoSync(provider.pages[provider.currentPageIndex].id)
                                      ? const Color(0xFF43B97F)
                                      : Colors.white38,
                                  size: 14,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  provider.isPageAutoSync(provider.pages[provider.currentPageIndex].id)
                                      ? '自動同期ON'
                                      : '自動同期OFF',
                                  style: TextStyle(
                                    color: provider.isPageAutoSync(provider.pages[provider.currentPageIndex].id)
                                        ? const Color(0xFF43B97F)
                                        : Colors.white38,
                                    fontSize: 10,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ]),
                            ),
                          ),
                        ]),
                        const SizedBox(height: 4),
                        Row(children: [
                          const Text('グループコード: ', style: TextStyle(color: Colors.white54, fontSize: 12)),
                          Text(provider.currentGroupId ?? '',
                              style: const TextStyle(
                                  color: Colors.white, fontSize: 15, fontWeight: FontWeight.w700,
                                  letterSpacing: 2)),
                        ]),
                      ])
                    : const Text('同期していません（ローカル保存のみ）',
                        style: TextStyle(color: Colors.white54, fontSize: 12)),
              ),
              const SizedBox(height: 16),

              if (!provider.isSyncEnabled) ...[
                // 新しいグループを作成
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton.icon(
                    icon: const Icon(Icons.add_link_rounded, size: 16),
                    label: const Text('新しい同期グループを作成'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF43B97F),
                      padding: const EdgeInsets.symmetric(vertical: 10),
                    ),
                    onPressed: () async {
                      try {
                        final code = await provider.createGroup();
                        setD(() {});
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                            content: Text('グループ作成完了: $code'),
                            backgroundColor: const Color(0xFF43B97F),
                            duration: const Duration(seconds: 4),
                          ));
                        }
                      } catch (e) {
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                            content: Text('エラー: $e'),
                            backgroundColor: Colors.redAccent,
                          ));
                        }
                      }
                    },
                  ),
                ),
                const SizedBox(height: 10),
                // グループコードで参加
                Row(children: [
                  Expanded(
                    child: TextField(
                      controller: codeCtrl,
                      style: const TextStyle(color: Colors.white, fontSize: 14,
                          fontWeight: FontWeight.w700, letterSpacing: 2),
                      textCapitalization: TextCapitalization.characters,
                      decoration: InputDecoration(
                        filled: true,
                        fillColor: Colors.white.withValues(alpha: 0.07),
                        hintText: 'グループコード (例: AB12CD)',
                        hintStyle: const TextStyle(color: Colors.white24,
                            fontSize: 12, letterSpacing: 0, fontWeight: FontWeight.normal),
                        border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: BorderSide.none),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF4FC3F7),
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    ),
                    onPressed: () async {
                      final code = codeCtrl.text.trim();
                      if (code.isEmpty) return;
                      try {
                        await provider.joinGroup(code);
                        setD(() {});
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                            content: Text('グループ「$code」に参加しました'),
                            backgroundColor: const Color(0xFF4FC3F7),
                          ));
                        }
                      } catch (e) {
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                            content: Text('参加エラー: $e'),
                            backgroundColor: Colors.redAccent,
                          ));
                        }
                      }
                    },
                    child: const Text('参加'),
                  ),
                ]),
              ] else ...[
                // ── アップロードボタン ──
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton.icon(
                    icon: const Icon(Icons.cloud_upload_rounded, size: 18),
                    label: const Text('クラウドにアップロード'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF43B97F),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                    onPressed: provider.isUploading || provider.isDownloading
                        ? null
                        : () {
                            Navigator.pop(dctx);
                            _showUploadPageSelector(ctx, provider);
                          },
                  ),
                ),
                const SizedBox(height: 4),
                const Text('この端末のマップをクラウドに送信',
                    style: TextStyle(color: Colors.white38, fontSize: 10)),
                const SizedBox(height: 12),

                // ── ダウンロードボタン ──
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton.icon(
                    icon: const Icon(Icons.cloud_download_rounded, size: 18),
                    label: const Text('クラウドからダウンロード'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF4FC3F7),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                    onPressed: provider.isUploading || provider.isDownloading
                        ? null
                        : () {
                            Navigator.pop(dctx);
                            _showDownloadPageSelector(ctx, provider);
                          },
                  ),
                ),
                const SizedBox(height: 4),
                const Text('クラウドのマップをこの端末に取り込み',
                    style: TextStyle(color: Colors.white38, fontSize: 10)),
                const SizedBox(height: 16),

                // ── グループ離脱 ──
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.link_off_rounded, size: 16, color: Colors.redAccent),
                    label: const Text('グループから離脱', style: TextStyle(color: Colors.redAccent)),
                    style: OutlinedButton.styleFrom(
                      side: const BorderSide(color: Colors.redAccent),
                      padding: const EdgeInsets.symmetric(vertical: 10),
                    ),
                    onPressed: () async {
                      await provider.leaveGroup();
                      setD(() {});
                      Navigator.pop(dctx);
                    },
                  ),
                ),
              ],
            ]),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dctx),
              child: const Text('閉じる', style: TextStyle(color: Colors.white54)),
            ),
          ],
        ),
      ),
    );
  }

  // ─── アップロード: ページ選択ダイアログ ─────────────────────────────────────

  void _showUploadPageSelector(BuildContext ctx, MindMapProvider provider) {
    final selected = <String>{provider.pages[provider.currentPageIndex].id};
    showDialog(
      context: ctx,
      barrierDismissible: false,
      builder: (dctx) => StatefulBuilder(
        builder: (sctx, setD) {
          final isBusy = provider.isUploading;
          return AlertDialog(
            backgroundColor: const Color(0xFF2A2A3E),
            title: Row(children: [
              const Icon(Icons.cloud_upload_rounded, color: Color(0xFF43B97F), size: 22),
              const SizedBox(width: 8),
              const Text('アップロードするマップ', style: TextStyle(color: Colors.white, fontSize: 14)),
            ]),
            content: SizedBox(
              width: 320,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                // 進捗バー
                if (isBusy) ...[
                  Text(provider.syncStatusText,
                      style: const TextStyle(color: Colors.white70, fontSize: 11)),
                  const SizedBox(height: 6),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: provider.syncProgress,
                      backgroundColor: Colors.white12,
                      valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFF43B97F)),
                      minHeight: 8,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text('${(provider.syncProgress * 100).toInt()}%',
                      style: const TextStyle(color: Color(0xFF43B97F), fontSize: 12, fontWeight: FontWeight.w700)),
                ] else ...[
                  // ページ選択リスト
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 300),
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: provider.pages.length,
                      itemBuilder: (_, i) {
                        final page = provider.pages[i];
                        final checked = selected.contains(page.id);
                        final isAutoSync = provider.isPageAutoSync(page.id);
                        return Row(children: [
                          Expanded(
                            child: CheckboxListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              controlAffinity: ListTileControlAffinity.leading,
                              activeColor: const Color(0xFF43B97F),
                              checkColor: Colors.white,
                              title: Text(page.name,
                                  style: const TextStyle(color: Colors.white, fontSize: 13)),
                              subtitle: Text(
                                  'ノード数: ${page.nodes.length}${i == provider.currentPageIndex ? '  (現在)' : ''}',
                                  style: const TextStyle(color: Colors.white38, fontSize: 10)),
                              value: checked,
                              onChanged: (v) => setD(() {
                                if (v == true) { selected.add(page.id); }
                                else { selected.remove(page.id); }
                              }),
                            ),
                          ),
                          // 自動同期トグル
                          Tooltip(
                            message: isAutoSync ? '自動同期: ON' : '自動同期: OFF',
                            child: InkWell(
                              borderRadius: BorderRadius.circular(16),
                              onTap: () {
                                provider.setPageAutoSync(page.id, !isAutoSync);
                                setD(() {});
                              },
                              child: Padding(
                                padding: const EdgeInsets.all(6),
                                child: Icon(
                                  isAutoSync ? Icons.sync_rounded : Icons.sync_disabled_rounded,
                                  color: isAutoSync ? const Color(0xFF43B97F) : Colors.white24,
                                  size: 18,
                                ),
                              ),
                            ),
                          ),
                        ]);
                      },
                    ),
                  ),
                  // 全選択 / 全解除
                  Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                    TextButton(
                      onPressed: () => setD(() => selected.addAll(provider.pages.map((p) => p.id))),
                      child: const Text('全選択', style: TextStyle(color: Colors.white54, fontSize: 11)),
                    ),
                    TextButton(
                      onPressed: () => setD(() => selected.clear()),
                      child: const Text('全解除', style: TextStyle(color: Colors.white54, fontSize: 11)),
                    ),
                  ]),
                  // 自動同期の説明
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Row(children: [
                      const Icon(Icons.sync_rounded, color: Color(0xFF43B97F), size: 12),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          '右の同期アイコンをONにすると、変更時に自動でクラウドに同期されます',
                          style: TextStyle(color: Colors.white.withValues(alpha: 0.3), fontSize: 9),
                        ),
                      ),
                    ]),
                  ),
                ],
              ]),
            ),
            actions: isBusy
                ? null
                : [
                    TextButton(
                      onPressed: () => Navigator.pop(dctx),
                      child: const Text('キャンセル', style: TextStyle(color: Colors.white54)),
                    ),
                    ElevatedButton(
                      style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF43B97F)),
                      onPressed: selected.isEmpty
                          ? null
                          : () async {
                              try {
                                // 進捗更新のためにlistenする
                                void listener() { if (sctx.mounted) setD(() {}); }
                                provider.addListener(listener);
                                await provider.uploadToCloud(selected.toList());
                                provider.removeListener(listener);
                                if (sctx.mounted) Navigator.pop(dctx);
                                if (mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                                    content: Text('アップロード完了'),
                                    backgroundColor: Color(0xFF43B97F),
                                    duration: Duration(seconds: 2),
                                  ));
                                }
                              } catch (e) {
                                if (sctx.mounted) Navigator.pop(dctx);
                                if (mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                                    content: Text('アップロードエラー: $e'),
                                    backgroundColor: Colors.redAccent,
                                  ));
                                }
                              }
                            },
                      child: Text('${selected.length}件 アップロード'),
                    ),
                  ],
          );
        },
      ),
    );
  }

  // ─── ダウンロード: クラウドページ選択ダイアログ ─────────────────────────────

  void _showDownloadPageSelector(BuildContext ctx, MindMapProvider provider) {
    // まずクラウドのページ一覧を取得
    List<MindMapPage>? cloudPages;
    String? errorMsg;
    final selected = <String>{};
    bool loading = true;

    showDialog(
      context: ctx,
      barrierDismissible: false,
      builder: (dctx) => StatefulBuilder(
        builder: (sctx, setD) {
          // 初回だけクラウドからページ取得
          if (loading && cloudPages == null && errorMsg == null) {
            provider.fetchCloudPageList().then((pages) {
              cloudPages = pages;
              loading = false;
              // デフォルト全選択
              selected.addAll(pages.map((p) => p.id));
              if (sctx.mounted) setD(() {});
            }).catchError((e) {
              errorMsg = e.toString();
              loading = false;
              if (sctx.mounted) setD(() {});
            });
          }

          final isBusy = provider.isDownloading;

          return AlertDialog(
            backgroundColor: const Color(0xFF2A2A3E),
            title: Row(children: [
              const Icon(Icons.cloud_download_rounded, color: Color(0xFF4FC3F7), size: 22),
              const SizedBox(width: 8),
              const Text('ダウンロードするマップ', style: TextStyle(color: Colors.white, fontSize: 14)),
            ]),
            content: SizedBox(
              width: 320,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                // 進捗バー
                if (isBusy) ...[
                  Text(provider.syncStatusText,
                      style: const TextStyle(color: Colors.white70, fontSize: 11)),
                  const SizedBox(height: 6),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: provider.syncProgress,
                      backgroundColor: Colors.white12,
                      valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFF4FC3F7)),
                      minHeight: 8,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text('${(provider.syncProgress * 100).toInt()}%',
                      style: const TextStyle(color: Color(0xFF4FC3F7), fontSize: 12, fontWeight: FontWeight.w700)),
                ] else if (loading) ...[
                  const SizedBox(height: 20),
                  const Center(child: CircularProgressIndicator(
                      valueColor: AlwaysStoppedAnimation<Color>(Color(0xFF4FC3F7)))),
                  const SizedBox(height: 12),
                  const Text('クラウドのデータを取得中...',
                      style: TextStyle(color: Colors.white54, fontSize: 12)),
                  const SizedBox(height: 20),
                ] else if (errorMsg != null) ...[
                  const SizedBox(height: 8),
                  Text('エラー: $errorMsg',
                      style: const TextStyle(color: Colors.redAccent, fontSize: 12)),
                  const SizedBox(height: 8),
                ] else if (cloudPages != null && cloudPages!.isEmpty) ...[
                  const SizedBox(height: 16),
                  const Text('クラウドにマップがありません',
                      style: TextStyle(color: Colors.white54, fontSize: 13)),
                  const SizedBox(height: 4),
                  const Text('先にアップロードしてください',
                      style: TextStyle(color: Colors.white38, fontSize: 11)),
                  const SizedBox(height: 16),
                ] else if (cloudPages != null) ...[
                  // ローカルに既にあるかどうかの表示
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 300),
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: cloudPages!.length,
                      itemBuilder: (_, i) {
                        final page = cloudPages![i];
                        final checked = selected.contains(page.id);
                        final existsLocal = provider.pages.any((p) => p.id == page.id);
                        return CheckboxListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          controlAffinity: ListTileControlAffinity.leading,
                          activeColor: const Color(0xFF4FC3F7),
                          checkColor: Colors.white,
                          title: Text(page.name,
                              style: const TextStyle(color: Colors.white, fontSize: 13)),
                          subtitle: Row(children: [
                            Expanded(
                              child: Text(
                                existsLocal
                                    ? 'ノード数: ${page.nodes.length}（ローカルを上書き）'
                                    : 'ノード数: ${page.nodes.length}（新規追加）',
                                style: TextStyle(
                                    color: existsLocal ? Colors.orangeAccent.withValues(alpha: 0.7) : Colors.white38,
                                    fontSize: 10),
                              ),
                            ),
                            const Icon(Icons.data_usage_rounded,
                                size: 9, color: Colors.white38),
                            const SizedBox(width: 2),
                            Text(
                              MindMapProvider.formatBytes(
                                  provider.calculatePageSizeBytes(page)),
                              style: const TextStyle(
                                  color: Colors.white54,
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600),
                            ),
                          ]),
                          value: checked,
                          onChanged: (v) => setD(() {
                            if (v == true) { selected.add(page.id); }
                            else { selected.remove(page.id); }
                          }),
                        );
                      },
                    ),
                  ),
                  Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                    TextButton(
                      onPressed: () => setD(() => selected.addAll(cloudPages!.map((p) => p.id))),
                      child: const Text('全選択', style: TextStyle(color: Colors.white54, fontSize: 11)),
                    ),
                    TextButton(
                      onPressed: () => setD(() => selected.clear()),
                      child: const Text('全解除', style: TextStyle(color: Colors.white54, fontSize: 11)),
                    ),
                  ]),
                ],
              ]),
            ),
            actions: isBusy
                ? null
                : [
                    TextButton(
                      onPressed: () => Navigator.pop(dctx),
                      child: const Text('キャンセル', style: TextStyle(color: Colors.white54)),
                    ),
                    if (cloudPages != null && cloudPages!.isNotEmpty) ...[
                      // クラウドから削除
                      TextButton(
                        onPressed: selected.isEmpty
                            ? null
                            : () async {
                                final confirm = await showDialog<bool>(
                                  context: sctx,
                                  builder: (cctx) => AlertDialog(
                                    backgroundColor: const Color(0xFF2A2A3E),
                                    title: const Text('クラウドから削除',
                                        style: TextStyle(color: Colors.white, fontSize: 14)),
                                    content: Text(
                                        '選択した ${selected.length} 件のマップをクラウドから削除します。\nこの操作は取り消せません。',
                                        style: const TextStyle(color: Colors.white70, fontSize: 13)),
                                    actions: [
                                      TextButton(
                                        onPressed: () => Navigator.pop(cctx, false),
                                        child: const Text('キャンセル',
                                            style: TextStyle(color: Colors.white54)),
                                      ),
                                      ElevatedButton(
                                        style: ElevatedButton.styleFrom(
                                            backgroundColor: Colors.redAccent),
                                        onPressed: () => Navigator.pop(cctx, true),
                                        child: const Text('削除する'),
                                      ),
                                    ],
                                  ),
                                );
                                if (confirm != true) return;
                                try {
                                  await provider.deleteCloudPages(selected.toList());
                                  // リストから削除分を除外
                                  cloudPages!.removeWhere((p) => selected.contains(p.id));
                                  selected.clear();
                                  if (sctx.mounted) setD(() {});
                                  if (mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                                      content: Text('クラウドから削除しました'),
                                      backgroundColor: Colors.redAccent,
                                      duration: Duration(seconds: 2),
                                    ));
                                  }
                                } catch (e) {
                                  if (mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                                      content: Text('削除エラー: $e'),
                                      backgroundColor: Colors.redAccent,
                                    ));
                                  }
                                }
                              },
                        child: Text('${selected.length}件 削除',
                            style: TextStyle(
                                color: selected.isEmpty ? Colors.white24 : Colors.redAccent,
                                fontSize: 12)),
                      ),
                      ElevatedButton(
                        style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF4FC3F7)),
                        onPressed: selected.isEmpty
                            ? null
                            : () async {
                                try {
                                  void listener() { if (sctx.mounted) setD(() {}); }
                                  provider.addListener(listener);
                                  await provider.downloadFromCloud(cloudPages!, selected.toList());
                                  provider.removeListener(listener);
                                  if (sctx.mounted) Navigator.pop(dctx);
                                  if (mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                                      content: Text('ダウンロード完了'),
                                      backgroundColor: Color(0xFF4FC3F7),
                                      duration: Duration(seconds: 2),
                                    ));
                                  }
                                } catch (e) {
                                  if (sctx.mounted) Navigator.pop(dctx);
                                  if (mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                                      content: Text('ダウンロードエラー: $e'),
                                      backgroundColor: Colors.redAccent,
                                    ));
                                  }
                                }
                              },
                        child: Text('${selected.length}件 ダウンロード'),
                      ),
                    ],
                  ],
          );
        },
      ),
    );
  }

  void _confirmClear(BuildContext context, MindMapProvider provider) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF2A2A3E),
        title: const Text('ページをリセット',
            style: TextStyle(color: Colors.white)),
        content: Text('「${provider.currentPage.name}」をリセットしますか？',
            style: const TextStyle(color: Colors.white70)),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('キャンセル',
                  style: TextStyle(color: Colors.white54))),
          ElevatedButton(
            onPressed: () {
              Navigator.pop(ctx);
              provider.clearCurrentPage();
              WidgetsBinding.instance
                  .addPostFrameCallback((_) => _centerOnRoot());
            },
            style:
                ElevatedButton.styleFrom(backgroundColor: Colors.red.shade400),
            child: const Text('リセット'),
          ),
        ],
      ),
    );
  }

  void _confirmDeletePage(BuildContext context, MindMapProvider provider) {
    _confirmDeletePageAt(context, provider, provider.currentPageIndex);
  }

  void _confirmDeletePageAt(
      BuildContext context, MindMapProvider provider, int index) {
    if (provider.pages.length <= 1) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('最後のページは削除できません')));
      return;
    }
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF2A2A3E),
        title:
            const Text('ページを削除', style: TextStyle(color: Colors.white)),
        content: Text('「${provider.pages[index].name}」を削除しますか？',
            style: const TextStyle(color: Colors.white70)),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('キャンセル',
                  style: TextStyle(color: Colors.white54))),
          ElevatedButton(
            onPressed: () {
              Navigator.pop(ctx);
              provider.deletePage(index);
            },
            style:
                ElevatedButton.styleFrom(backgroundColor: Colors.red.shade400),
            child: const Text('削除'),
          ),
        ],
      ),
    );
  }

  // ─── Ctrl+C / Ctrl+V / Delete キーボードショートカット ────────────────────

  void _handleSingleNodeCopy(String nodeId, MindMapProvider provider) {
    setState(() {
      _clipboard = {nodeId};
      _clipboardConnections = [];
    });
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('ノードをコピーしました'),
        duration: Duration(seconds: 1),
        backgroundColor: Color(0xFF2A2A3E),
      ),
    );
  }

  // ─── ノード整列（範囲選択時） ──────────────────────────────────────────────

  /// 選択ノードを横一列に並べる（Y座標を揃え、X座標を等間隔に配置）
  void _alignNodesHorizontally(MindMapProvider provider) {
    if (_rangeSelectedIds.length < 2) return;
    final nodes = <MindMapNode>[];
    for (final id in _rangeSelectedIds) {
      final n = provider.nodes[id];
      if (n != null) nodes.add(n);
    }
    if (nodes.length < 2) return;
    // X座標でソート
    nodes.sort((a, b) => a.position.dx.compareTo(b.position.dx));
    // 平均Y座標を基準にする
    final avgY = nodes.map((n) => n.position.dy).reduce((a, b) => a + b) / nodes.length;
    // ノード間に十分なギャップを確保
    const gap = 80.0;
    double currentX = nodes.first.position.dx;
    for (final node in nodes) {
      if (node.id != nodes.first.id) {
        currentX += gap;
      }
      provider.updateNodePosition(node.id, Offset(currentX, avgY));
      currentX += node.width;
    }
    setState(() {});
  }

  /// 選択ノードを縦一列に並べる（X座標を揃え、Y座標を等間隔に配置）
  void _alignNodesVertically(MindMapProvider provider) {
    if (_rangeSelectedIds.length < 2) return;
    final nodes = <MindMapNode>[];
    for (final id in _rangeSelectedIds) {
      final n = provider.nodes[id];
      if (n != null) nodes.add(n);
    }
    if (nodes.length < 2) return;
    // Y座標でソート
    nodes.sort((a, b) => a.position.dy.compareTo(b.position.dy));
    // 平均X座標を基準にする
    final avgX = nodes.map((n) => n.position.dx).reduce((a, b) => a + b) / nodes.length;
    // ノード間に十分なギャップを確保
    const gap = 60.0;
    double currentY = nodes.first.position.dy;
    for (final node in nodes) {
      if (node.id != nodes.first.id) {
        currentY += gap;
      }
      provider.updateNodePosition(node.id, Offset(avgX, currentY));
      currentY += node.visualHeight;
    }
    setState(() {});
  }

  void _handleCopy(MindMapProvider provider) {
    if (_rangeSelectedIds.isNotEmpty) {
      setState(() {
        _clipboard = Set.of(_rangeSelectedIds);
        _clipboardConnections = provider.connections
            .where((c) =>
                _clipboard.contains(c.fromId) &&
                _clipboard.contains(c.toId))
            .toList();
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('${_clipboard.length} 個のノードをコピーしました'),
          duration: const Duration(seconds: 1),
          backgroundColor: const Color(0xFF2A2A3E),
        ),
      );
    }
  }

  void _handlePaste(MindMapProvider provider) {
    if (_clipboard.isEmpty) return;
    final newIds =
        provider.pasteNodes(_clipboard, _clipboardConnections);
    setState(() {
      _rangeSelectMode = true;
      _rangeSelectedIds
        ..clear()
        ..addAll(newIds);
    });
  }

  // ─── Ctrl+1〜9 のページ切り替えヘルパー ─────────────────────────────────────

  /// LogicalKeyboardKey から 0-indexed のページインデックスを返す（1→0, 2→1 ... 9→8）
  int? _getDigitIndex(LogicalKeyboardKey key) {
    const digits = [
      LogicalKeyboardKey.digit1, LogicalKeyboardKey.digit2,
      LogicalKeyboardKey.digit3, LogicalKeyboardKey.digit4,
      LogicalKeyboardKey.digit5, LogicalKeyboardKey.digit6,
      LogicalKeyboardKey.digit7, LogicalKeyboardKey.digit8,
      LogicalKeyboardKey.digit9,
    ];
    final i = digits.indexOf(key);
    return i >= 0 ? i : null;
  }

  // ─── カスタムキーバインド対応：キー→コマンド解決 ─────────────────────────────

  /// LogicalKeyboardKey をショートカット表示文字列に変換
  static String? _logicalKeyLabel(LogicalKeyboardKey key) {
    // AOT(release)ビルドで const map<LogicalKeyboardKey,...> が評価エラーになるため
    // switch 式で代替する
    if (key == LogicalKeyboardKey.keyA) return 'A';
    if (key == LogicalKeyboardKey.keyB) return 'B';
    if (key == LogicalKeyboardKey.keyC) return 'C';
    if (key == LogicalKeyboardKey.keyD) return 'D';
    if (key == LogicalKeyboardKey.keyE) return 'E';
    if (key == LogicalKeyboardKey.keyF) return 'F';
    if (key == LogicalKeyboardKey.keyG) return 'G';
    if (key == LogicalKeyboardKey.keyH) return 'H';
    if (key == LogicalKeyboardKey.keyI) return 'I';
    if (key == LogicalKeyboardKey.keyJ) return 'J';
    if (key == LogicalKeyboardKey.keyK) return 'K';
    if (key == LogicalKeyboardKey.keyL) return 'L';
    if (key == LogicalKeyboardKey.keyM) return 'M';
    if (key == LogicalKeyboardKey.keyN) return 'N';
    if (key == LogicalKeyboardKey.keyO) return 'O';
    if (key == LogicalKeyboardKey.keyP) return 'P';
    if (key == LogicalKeyboardKey.keyQ) return 'Q';
    if (key == LogicalKeyboardKey.keyR) return 'R';
    if (key == LogicalKeyboardKey.keyS) return 'S';
    if (key == LogicalKeyboardKey.keyT) return 'T';
    if (key == LogicalKeyboardKey.keyU) return 'U';
    if (key == LogicalKeyboardKey.keyV) return 'V';
    if (key == LogicalKeyboardKey.keyW) return 'W';
    if (key == LogicalKeyboardKey.keyX) return 'X';
    if (key == LogicalKeyboardKey.keyY) return 'Y';
    if (key == LogicalKeyboardKey.keyZ) return 'Z';
    if (key == LogicalKeyboardKey.digit0) return '0';
    if (key == LogicalKeyboardKey.digit1) return '1';
    if (key == LogicalKeyboardKey.digit2) return '2';
    if (key == LogicalKeyboardKey.digit3) return '3';
    if (key == LogicalKeyboardKey.digit4) return '4';
    if (key == LogicalKeyboardKey.digit5) return '5';
    if (key == LogicalKeyboardKey.digit6) return '6';
    if (key == LogicalKeyboardKey.digit7) return '7';
    if (key == LogicalKeyboardKey.digit8) return '8';
    if (key == LogicalKeyboardKey.digit9) return '9';
    if (key == LogicalKeyboardKey.f1)  return 'F1';
    if (key == LogicalKeyboardKey.f2)  return 'F2';
    if (key == LogicalKeyboardKey.f3)  return 'F3';
    if (key == LogicalKeyboardKey.f4)  return 'F4';
    if (key == LogicalKeyboardKey.f5)  return 'F5';
    if (key == LogicalKeyboardKey.f6)  return 'F6';
    if (key == LogicalKeyboardKey.f7)  return 'F7';
    if (key == LogicalKeyboardKey.f8)  return 'F8';
    if (key == LogicalKeyboardKey.f9)  return 'F9';
    if (key == LogicalKeyboardKey.f10) return 'F10';
    if (key == LogicalKeyboardKey.f11) return 'F11';
    if (key == LogicalKeyboardKey.f12) return 'F12';
    if (key == LogicalKeyboardKey.delete)    return 'Delete';
    if (key == LogicalKeyboardKey.backspace) return 'Backspace';
    if (key == LogicalKeyboardKey.escape)    return 'Esc';
    if (key == LogicalKeyboardKey.tab)       return 'Tab';
    if (key == LogicalKeyboardKey.enter)     return 'Enter';
    if (key == LogicalKeyboardKey.space)     return 'Space';
    if (key == LogicalKeyboardKey.arrowUp)    return '↑';
    if (key == LogicalKeyboardKey.arrowDown)  return '↓';
    if (key == LogicalKeyboardKey.arrowLeft)  return '←';
    if (key == LogicalKeyboardKey.arrowRight) return '→';
    return null;
  }

  /// 現在押されているキーの組み合わせ文字列を返す（例: "Ctrl+B", "Ctrl+Shift+N"）
  String _getPressedKeyCombo(KeyEvent event) {
    final isCtrl = HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;
    final isShift = HardwareKeyboard.instance.isShiftPressed;
    final label = _logicalKeyLabel(event.logicalKey);
    if (label == null) return '';
    final parts = <String>[];
    if (isCtrl) parts.add('Ctrl');
    if (isShift) parts.add('Shift');
    parts.add(label);
    return parts.join('+');
  }

  /// キーコンボに対応するコマンドIDを返す
  /// カスタムバインディングを優先し、なければデフォルトを使用
  String? _commandForKeyCombo(String combo) {
    if (combo.isEmpty) return null;
    final normalized = combo.trim().toLowerCase();
    for (final cmd in _commandDefs) {
      final id = cmd['id']!;
      if (_fixedCommands.contains(id)) continue;
      final bound = (_customKeyBindings[id] ?? cmd['defaultKey']!)
          .trim()
          .toLowerCase();
      if (bound == normalized) return id;
    }
    return null;
  }

  // ─── 矢印キーでマップをスクロール移動 ─────────────────────────────────────
  void _handleArrowKey(LogicalKeyboardKey key, TransformationController ctrl) {
    const double step = 80.0;
    double dx = 0, dy = 0;
    if (key == LogicalKeyboardKey.arrowLeft)  dx = step;
    if (key == LogicalKeyboardKey.arrowRight) dx = -step;
    if (key == LogicalKeyboardKey.arrowUp)    dy = step;
    if (key == LogicalKeyboardKey.arrowDown)  dy = -step;
    final m = Matrix4.copy(ctrl.value);
    m.setTranslationRaw(
      m.getTranslation().x + dx,
      m.getTranslation().y + dy,
      0,
    );
    ctrl.value = m;
    _lastMatrix = m.clone();
  }

  void _handleDeleteKey(BuildContext ctx, MindMapProvider provider) {
    if (_rangeSelectedIds.isNotEmpty) {
      _confirmDeleteSelected(ctx, provider);
    } else if (_selectedConnections.isNotEmpty) {
      final conns = Set.of(_selectedConnections);
      _resetInteractionState();
      for (final conn in conns) {
        provider.disconnectNodes(conn.fromId, conn.toId);
      }
    } else if (_actionNodeId != null) {
      // 単体ノードが選択されている場合も削除（オーバーレイを先に閉じる）
      final nodeId = _actionNodeId!;
      _removeOverlay();
      _deleteNodeWithChildCheck(ctx, nodeId);
    }
  }

  // ─── 範囲選択：選択ノードの一括削除確認 ──────────────────────────────────────

  void _confirmDeleteSelected(
      BuildContext context, MindMapProvider provider) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF2A2A3E),
        title: const Text('ノードを一括削除',
            style: TextStyle(color: Colors.white)),
        content: Text(
            '${_rangeSelectedIds.length} 個のノードを削除しますか？',
            style: const TextStyle(color: Colors.white70)),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('キャンセル',
                  style: TextStyle(color: Colors.white54))),
          ElevatedButton(
            onPressed: () {
              Navigator.pop(ctx);
              provider.deleteNodes(Set.of(_rangeSelectedIds));
              setState(() {
                _rangeSelectedIds.clear();
                _rangeSelectMode = false;
              });
            },
            style: ElevatedButton.styleFrom(
                backgroundColor: Colors.red.shade400),
            child: const Text('削除'),
          ),
        ],
      ),
    );
  }

  // ─── グループラベルのタップ可能ウィジェット ──────────────────────────────────

  Map<String, int> _groupColorOverrides(MindMapProvider provider) {
    final co = <String, int>{};
    for (final name in provider.namedGroups.keys) {
      final ci = provider.getGroupColorIndex(name);
      if (ci >= 0) co[name] = ci;
    }
    return co;
  }

  Map<String, double> _groupFontSizeOverrides(MindMapProvider provider) {
    final fs = <String, double>{};
    for (final name in provider.namedGroups.keys) {
      fs[name] = provider.getGroupFontSize(name);
    }
    return fs;
  }

  Map<String, String> _groupFontFamilyOverrides(MindMapProvider provider) {
    final ff = <String, String>{};
    for (final name in provider.namedGroups.keys) {
      final f = provider.getGroupFontFamily(name);
      if (f.isNotEmpty) ff[name] = f;
    }
    return ff;
  }

  Map<String, List<double>> _groupPaddingOverrides(MindMapProvider provider) {
    final pd = <String, List<double>>{};
    for (final name in provider.namedGroups.keys) {
      final p = provider.getGroupPadding(name);
      if (p.any((v) => v > 0)) pd[name] = p;
    }
    return pd;
  }

  /// グループ枠の右下に拡張ハンドルを配置（ドラッグでパディング調整）
  List<Widget> _buildGroupResizeHandles(MindMapProvider provider,
      Map<String, MindMapNode> nodes, TransformationController ctrl) {
    final bounds = _GroupBackgroundPainter.computeBounds(
        provider.namedGroups, nodes,
        _groupColorOverrides(provider),
        _groupFontSizeOverrides(provider),
        _groupFontFamilyOverrides(provider),
        _groupPaddingOverrides(provider));
    const pad = 14.0;
    final widgets = <Widget>[];
    for (final b in bounds) {
      // 枠の右下角に透明な拡張ハンドルを配置（ホバー時のみ薄く表示）
      const handleSize = 22.0;
      final left = b.maxX + pad - handleSize / 2;
      final top = b.maxY + pad - handleSize / 2;
      widgets.add(Positioned(
        left: left,
        top: top,
        width: handleSize,
        height: handleSize,
        child: _GroupResizeHandle(
          color: b.color,
          onPanUpdate: (details) {
            final cur = provider.getGroupPadding(b.name);
            final scale = ctrl.value.getMaxScaleOnAxis();
            final dx = details.delta.dx / scale;
            final dy = details.delta.dy / scale;
            final newPad = [
              cur[0],
              cur[1],
              (cur.length > 2 ? cur[2] : 0.0) + dx,
              (cur.length > 3 ? cur[3] : 0.0) + dy,
            ];
            provider.setGroupPadding(b.name, newPad);
          },
        ),
      ));
    }
    return widgets;
  }

  List<Widget> _buildGroupLabelTaps(MindMapProvider provider,
      Map<String, MindMapNode> nodes, TransformationController ctrl) {
    final bounds = _GroupBackgroundPainter.computeBounds(
        provider.namedGroups, nodes,
        _groupColorOverrides(provider),
        _groupFontSizeOverrides(provider),
        _groupFontFamilyOverrides(provider),
        _groupPaddingOverrides(provider));
    const pad = 14.0;
    const labelH = 26.0;
    final widgets = <Widget>[];

    for (final b in bounds) {
      // 長い名前が折り返す場合に備えてグループ幅をラベル幅の上限に使う
      final boxW = (b.maxX + pad) - (b.minX - pad);
      final measuredW = _measureGroupLabelWidth(b.name);
      final labelW = b.name.isNotEmpty
          ? (measuredW > boxW ? boxW : measuredW + 22)
          : 24.0;
      // 折り返し行数に応じてタップ領域の高さも広げる
      final estimatedLines = (measuredW / boxW.clamp(1.0, double.infinity)).ceil().clamp(1, 4);
      final tapH = labelH * estimatedLines + pad + 2;
      widgets.add(Positioned(
        left: b.minX - pad,
        top: b.minY - pad - labelH * estimatedLines,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _showGroupLabelMenu(
              context, provider, b.name, b.nodeIds, b.color, ctrl),
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: SizedBox(
              width: labelW,
              height: tapH,
            ),
          ),
        ),
      ));
    }
    return widgets;
  }

  double _measureGroupLabelWidth(String text) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    return tp.width;
  }

  /// グループ領域全体のダブルタップ対応（ノードの上に配置）
  List<Widget> _buildGroupAreaTaps(MindMapProvider provider,
      Map<String, MindMapNode> nodes, TransformationController ctrl) {
    final bounds = _GroupBackgroundPainter.computeBounds(
        provider.namedGroups, nodes,
        _groupColorOverrides(provider),
        _groupFontSizeOverrides(provider),
        _groupFontFamilyOverrides(provider),
        _groupPaddingOverrides(provider));
    const pad = 14.0;
    const labelH = 26.0;
    final widgets = <Widget>[];

    for (final b in bounds) {
      final w = (b.maxX + pad) - (b.minX - pad);
      final h = (b.maxY + pad) - (b.minY - pad - labelH);
      widgets.add(Positioned(
        left: b.minX - pad,
        top: b.minY - pad - labelH,
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onDoubleTap: () => _showGroupLabelMenu(
              context, provider, b.name, b.nodeIds, b.color, ctrl),
          child: SizedBox(width: w, height: h),
        ),
      ));
    }
    return widgets;
  }

  void _showGroupLabelMenu(BuildContext ctx, MindMapProvider provider,
      String groupName, Set<String> nodeIds, Color color,
      TransformationController ctrl) {
    _removeOverlay();

    // グループの中心座標を画面座標に変換
    final validNodes = <MindMapNode>[];
    for (final id in nodeIds) {
      final n = provider.nodes[id];
      if (n != null) validNodes.add(n);
    }
    if (validNodes.isEmpty) return;
    double minX = double.infinity, minY = double.infinity;
    for (final n in validNodes) {
      if (n.position.dx < minX) minX = n.position.dx;
      if (n.position.dy < minY) minY = n.position.dy;
    }
    final labelCanvasPos = Offset(minX, minY - 26);
    final screenPos = _canvasToGlobal(labelCanvasPos, ctrl);

    showDialog(
      context: ctx,
      barrierColor: Colors.black26,
      builder: (dctx) {
        final renameCtrl = TextEditingController(text: groupName);
        return StatefulBuilder(builder: (dctx, setDState) {
        final curColorIdx = provider.getGroupColorIndex(groupName);
        return AlertDialog(
          backgroundColor: const Color(0xFF1A1A30),
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(18),
              side: BorderSide(color: color.withValues(alpha: 0.4))),
          title: Row(children: [
            Container(
              width: 14, height: 14,
              decoration: BoxDecoration(
                color: color, borderRadius: BorderRadius.circular(3)),
            ),
            const SizedBox(width: 10),
            Expanded(child: Text(
                groupName.isEmpty ? '（名前なし）' : groupName,
                style: TextStyle(color: color, fontSize: 15,
                    fontWeight: FontWeight.w700),
                overflow: TextOverflow.ellipsis)),
            Text('${validNodes.length}個',
                style: const TextStyle(color: Colors.white38, fontSize: 11)),
          ]),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            // 名前変更
            TextField(
              controller: renameCtrl,
              style: const TextStyle(color: Colors.white, fontSize: 14),
              decoration: InputDecoration(
                filled: true,
                fillColor: Colors.white.withValues(alpha: 0.07),
                labelText: 'グループ名',
                labelStyle: const TextStyle(color: Colors.white38, fontSize: 12),
                border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: BorderSide.none),
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              ),
              onSubmitted: (_) {
                final newName = renameCtrl.text.trim();
                if (newName != groupName) {
                  provider.renameNamedGroup(groupName, newName);
                }
                Navigator.pop(dctx);
              },
            ),
            const SizedBox(height: 12),
            // ── 色変更 ──
            Row(mainAxisAlignment: MainAxisAlignment.center,
              children: List.generate(
                _GroupBackgroundPainter.groupColors.length, (i) {
                final c = _GroupBackgroundPainter.groupColors[i];
                final isOn = curColorIdx == i ||
                    (curColorIdx < 0 && c.value == color.value);
                return GestureDetector(
                  onTap: () {
                    provider.setGroupColor(groupName, i);
                    setDState(() {});
                  },
                  child: Container(
                    width: 24, height: 24,
                    margin: const EdgeInsets.symmetric(horizontal: 2),
                    decoration: BoxDecoration(
                      color: c, shape: BoxShape.circle,
                      border: isOn
                          ? Border.all(color: Colors.white, width: 2.5)
                          : Border.all(color: Colors.white.withValues(alpha: 0.15)),
                      boxShadow: isOn ? [BoxShadow(
                          color: c.withValues(alpha: 0.5),
                          blurRadius: 6, spreadRadius: 1)] : null,
                    ),
                  ),
                );
              }),
            ),
            const SizedBox(height: 14),
            // ── フォントサイズ ──
            Row(children: [
              const Icon(Icons.text_fields_rounded,
                  color: Colors.white38, size: 14),
              const SizedBox(width: 4),
              const Text('文字サイズ',
                  style: TextStyle(color: Colors.white38, fontSize: 10)),
              Expanded(child: SliderTheme(
                data: SliderThemeData(
                  trackHeight: 2,
                  thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
                  activeTrackColor: color,
                  inactiveTrackColor: Colors.white.withValues(alpha: 0.1),
                  thumbColor: Colors.white,
                  overlayShape: const RoundSliderOverlayShape(overlayRadius: 10),
                ),
                child: Slider(
                  value: provider.getGroupFontSize(groupName),
                  min: 8, max: 24,
                  onChanged: (v) {
                    provider.setGroupFontSize(groupName, v);
                    setDState(() {});
                  },
                ),
              )),
              Text('${provider.getGroupFontSize(groupName).round()}',
                  style: TextStyle(color: color, fontSize: 10)),
            ]),
            const SizedBox(height: 14),
            // ── 整列モード（行数 / 列数）──
            Row(children: [
              const Icon(Icons.grid_view_rounded,
                  color: Colors.white38, size: 14),
              const SizedBox(width: 4),
              const Text('整列',
                  style: TextStyle(color: Colors.white38, fontSize: 10)),
              const SizedBox(width: 6),
              // モード切替ボタン
              GestureDetector(
                onTap: () {
                  final cur = provider.getGroupLayoutMode(groupName);
                  provider.setGroupLayoutMode(
                      groupName, cur == 'row' ? 'col' : 'row');
                  setDState(() {});
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: color.withValues(alpha: 0.5)),
                  ),
                  child: Text(
                    provider.getGroupLayoutMode(groupName) == 'col'
                        ? '列数'
                        : '行数',
                    style: TextStyle(
                        color: color,
                        fontSize: 10,
                        fontWeight: FontWeight.w700),
                  ),
                ),
              ),
              Expanded(child: SliderTheme(
                data: SliderThemeData(
                  trackHeight: 2,
                  thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
                  activeTrackColor: color,
                  inactiveTrackColor: Colors.white.withValues(alpha: 0.1),
                  thumbColor: Colors.white,
                  overlayShape: const RoundSliderOverlayShape(overlayRadius: 10),
                ),
                child: Slider(
                  value: provider.getGroupLayoutRows(groupName).toDouble(),
                  min: 1, max: 10, divisions: 9,
                  onChanged: (v) {
                    provider.setGroupLayoutRows(groupName, v.round());
                    setDState(() {});
                  },
                ),
              )),
              Text('${provider.getGroupLayoutRows(groupName)}',
                  style: TextStyle(color: color, fontSize: 10)),
            ]),
            const SizedBox(height: 14),
            // ボタン一覧
            _GroupMenuBtn(
              icon: Icons.auto_awesome_mosaic_rounded,
              label: 'ノードを整列',
              color: const Color(0xFFFFB347),
              onTap: () {
                Navigator.pop(dctx);
                provider.arrangeGroup(groupName);
              },
            ),
            const SizedBox(height: 6),
            _GroupMenuBtn(
              icon: Icons.select_all_rounded,
              label: 'ノードを選択',
              color: const Color(0xFF4FC3F7),
              onTap: () {
                Navigator.pop(dctx);
                setState(() {
                  _rangeSelectMode = true;
                  _rangeSelectedIds.clear();
                  _rangeSelectedIds.addAll(
                    nodeIds.where((id) => provider.nodes.containsKey(id)));
                });
              },
            ),
            const SizedBox(height: 6),
            _GroupMenuBtn(
              icon: Icons.delete_rounded,
              label: '付箋を削除（ノードは残す）',
              color: Colors.redAccent,
              onTap: () {
                Navigator.pop(dctx);
                provider.removeNamedGroup(groupName);
              },
            ),
          ]),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dctx),
              child: const Text('閉じる',
                  style: TextStyle(color: Colors.white54)),
            ),
            ElevatedButton(
              onPressed: () {
                final newName = renameCtrl.text.trim();
                if (newName != groupName) {
                  provider.renameNamedGroup(groupName, newName);
                }
                Navigator.pop(dctx);
              },
              style: ElevatedButton.styleFrom(backgroundColor: color),
              child: const Text('保存'),
            ),
          ],
        );
        });
      },
    );
  }

  // ─── 範囲選択：グループ名を付ける ──────────────────────────────────────────

  void _showNameGroupDialog(BuildContext ctx, MindMapProvider provider) {
    if (_rangeSelectedIds.isEmpty) return;
    final ctrl = TextEditingController();

    void _saveGroup(BuildContext dctx, String input) {
      String name = input.trim();
      // 同名が既にあるなら連番を付ける（空文字同士の衝突も回避）
      String baseName = name;
      if (provider.namedGroups.containsKey(name)) {
        int idx = 2;
        while (provider.namedGroups.containsKey(
            baseName.isEmpty ? '($idx)' : '$baseName $idx')) {
          idx++;
        }
        name = baseName.isEmpty ? '($idx)' : '$baseName $idx';
      }
      provider.setNamedGroup(name, Set.of(_rangeSelectedIds));
      Navigator.pop(dctx);
      if (mounted) {
        final displayName = name.isEmpty ? '（名前なし）' : name;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('グループ「$displayName」を保存しました（${_rangeSelectedIds.length}個）'),
            backgroundColor: const Color(0xFFFFB347),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    }

    showDialog(
      context: ctx,
      builder: (dctx) => AlertDialog(
        backgroundColor: const Color(0xFF2A2A3E),
        title: const Text('グループ化',
            style: TextStyle(color: Colors.white, fontSize: 14)),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(
            controller: ctrl,
            autofocus: true,
            style: const TextStyle(color: Colors.white, fontSize: 14),
            decoration: InputDecoration(
              filled: true,
              fillColor: Colors.white.withValues(alpha: 0.07),
              hintText: 'グループ名（空欄でもOK）',
              hintStyle: const TextStyle(color: Colors.white38),
              border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide.none),
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            ),
            onSubmitted: (v) => _saveGroup(dctx, v),
          ),
          const SizedBox(height: 8),
          Text('${_rangeSelectedIds.length}個のノードを選択中',
              style: const TextStyle(color: Colors.white38, fontSize: 11)),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dctx),
              child: const Text('キャンセル',
                  style: TextStyle(color: Colors.white54))),
          ElevatedButton(
            onPressed: () => _saveGroup(dctx, ctrl.text),
            style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFFFB347)),
            child: const Text('グループ化'),
          ),
        ],
      ),
    );
  }

  void _showGroupListDialog(BuildContext ctx, MindMapProvider provider) {
    final groups = provider.namedGroups;
    if (groups.isEmpty) return;
    final ctrl = _ctrlFor(provider.currentPage.id);
    int colorIdx = 0;
    showDialog(
      context: ctx,
      builder: (dctx) => AlertDialog(
        backgroundColor: const Color(0xFF2A2A3E),
        title: const Text('グループ一覧',
            style: TextStyle(color: Colors.white, fontSize: 14)),
        content: SizedBox(
          width: 320,
          child: ListView(
            shrinkWrap: true,
            children: groups.entries.map((e) {
              final validIds = e.value.where((id) => provider.nodes.containsKey(id)).toSet();
              final gColor = _GroupBackgroundPainter.groupColors[
                  colorIdx % _GroupBackgroundPainter.groupColors.length];
              colorIdx++;
              final displayName = e.key.isEmpty ? '（名前なし）' : e.key;

              void navigateToGroup() {
                Navigator.pop(dctx);
                if (validIds.isEmpty) return;
                double cx = 0, cy = 0;
                for (final id in validIds) {
                  final n = provider.nodes[id]!;
                  cx += n.center.dx;
                  cy += n.center.dy;
                }
                cx /= validIds.length;
                cy /= validIds.length;
                final scale = _percentToScale(_scalePercent);
                ctrl.value = _matrixFor(Offset(cx - 80, cy - 28), scale);
                _lastMatrix = ctrl.value.clone();
              }

              return ListTile(
                leading: Container(
                  width: 12, height: 12,
                  decoration: BoxDecoration(
                    color: gColor, borderRadius: BorderRadius.circular(3)),
                ),
                title: Text(displayName,
                    style: TextStyle(color: gColor, fontSize: 13,
                        fontWeight: FontWeight.w600)),
                subtitle: Text('${validIds.length}個のノード',
                    style: const TextStyle(color: Colors.white38, fontSize: 10)),
                // グループ名タップで移動
                onTap: navigateToGroup,
                trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                  // 選択
                  IconButton(
                    icon: const Icon(Icons.select_all_rounded,
                        color: Color(0xFF4FC3F7), size: 18),
                    tooltip: '選択',
                    onPressed: () {
                      Navigator.pop(dctx);
                      setState(() {
                        _rangeSelectMode = true;
                        _rangeSelectedIds.clear();
                        _rangeSelectedIds.addAll(validIds);
                      });
                      if (validIds.isNotEmpty) {
                        double cx = 0, cy = 0;
                        for (final id in validIds) {
                          final n = provider.nodes[id]!;
                          cx += n.center.dx;
                          cy += n.center.dy;
                        }
                        cx /= validIds.length;
                        cy /= validIds.length;
                        final scale = _percentToScale(_scalePercent);
                        ctrl.value = _matrixFor(Offset(cx - 80, cy - 28), scale);
                        _lastMatrix = ctrl.value.clone();
                      }
                    },
                  ),
                  // 削除
                  IconButton(
                    icon: const Icon(Icons.delete_outline,
                        color: Colors.redAccent, size: 18),
                    tooltip: '削除',
                    onPressed: () {
                      provider.removeNamedGroup(e.key);
                      Navigator.pop(dctx);
                      if (provider.namedGroups.isNotEmpty) {
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          if (mounted) _showGroupListDialog(ctx, provider);
                        });
                      }
                    },
                  ),
                ]),
              );
            }).toList(),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dctx),
              child: const Text('閉じる',
                  style: TextStyle(color: Colors.white54))),
        ],
      ),
    );
  }

  // ─── クラウド同期（Ctrl+S / Ctrl+D）──────────────────────────────────────
  // ─── 複数ノード選択オーバーレイ（単品と同スタイル）──────────────────────────────

  void _showMultiNodeActionOverlay(BuildContext ctx,
      MindMapProvider provider, TransformationController ctrl) {
    _removeOverlay();

    // 選択ノードの中心画面座標を計算
    double sumX = 0, sumY = 0;
    double minY = double.infinity;
    for (final id in _rangeSelectedIds) {
      final n = provider.nodes[id];
      if (n == null) continue;
      sumX += n.position.dx + n.width / 2;
      sumY += n.position.dy + n.visualHeight / 2;
      final top = n.position.dy;
      if (top < minY) minY = top;
    }
    final count = _rangeSelectedIds.length;
    final centerCanvas = Offset(sumX / count, minY);
    var screenPos = _canvasToGlobal(centerCanvas, ctrl);
    final mq = MediaQuery.of(ctx);
    screenPos = Offset(
      screenPos.dx.clamp(0.0, mq.size.width),
      screenPos.dy.clamp(0.0, mq.size.height),
    );

    _overlayEntry = OverlayEntry(
      builder: (_) => _MultiNodeActionOverlay(
        screenPos: screenPos,
        count: count,
        onClose: () {
          _removeOverlay();
        },
        onBulkEdit: () {
          _removeOverlay();
          _showBulkEditSheet(ctx, provider);
        },
        onBulkAI: () {
          _removeOverlay();
          _showBulkAISheet(ctx, provider);
        },
        onDelete: () {
          _removeOverlay();
          _confirmDeleteSelected(ctx, provider);
        },
        onCopy: () {
          _removeOverlay();
          _handleCopy(provider);
        },
        onGroup: () {
          _removeOverlay();
          _showNameGroupDialog(ctx, provider);
        },
        onAlign: _isDesktop
            ? () {
                _removeOverlay();
                _alignNodesHorizontally(provider);
              }
            : null,
      ),
    );
    Overlay.of(ctx).insert(_overlayEntry!);
  }

  // ─── 複数ノード一括編集 ───────────────────────────────────────────────────────

  /// 複数ノード一括編集ボトムシート（AppBarボタン & Ctrl離しで起動）
  void _showBulkEditSheet(BuildContext ctx, MindMapProvider provider) {
    if (_rangeSelectedIds.isEmpty) return;
    showModalBottomSheet(
      context: ctx,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _BulkEditSheet(
        selectedIds: Set.of(_rangeSelectedIds),
        provider: provider,
        onClose: () {},
      ),
    );
  }

  /// AI一括適用ボトムシート（ショートカット + AppBarボタンで起動）
  void _showBulkAISheet(BuildContext ctx, MindMapProvider provider) {
    if (_rangeSelectedIds.isEmpty) return;
    showModalBottomSheet(
      context: ctx,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _BulkAISheet(
        selectedIds: Set.of(_rangeSelectedIds),
        provider: provider,
      ),
    );
  }

  // ─── 問い合わせフォーム ────────────────────────────────────────────────────

  /// ユーザー向け問い合わせダイアログ（送信＋返信確認）
  void _showInquiryDialog(BuildContext ctx, MindMapProvider provider) {
    showDialog(
      context: ctx,
      builder: (dctx) => _InquiryDialog(provider: provider),
    );
  }

  // ─── 開発者モード ──────────────────────────────────────────────────────────

  /// 開発者モード用パスワードダイアログ
  void _showDeveloperPasswordDialog(BuildContext ctx, MindMapProvider provider) {
    final pwCtrl = TextEditingController();
    bool obscure = true;
    showDialog(
      context: ctx,
      builder: (dctx) => StatefulBuilder(
        builder: (sctx, setD) => AlertDialog(
          backgroundColor: const Color(0xFF1A1A2E),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Row(children: [
            Icon(Icons.lock_rounded, color: Color(0xFFBA68C8), size: 20),
            SizedBox(width: 8),
            Text('認証が必要です', style: TextStyle(color: Colors.white, fontSize: 16)),
          ]),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('開発者モードにはパスワードが必要です',
                style: TextStyle(color: Colors.white54, fontSize: 13)),
            const SizedBox(height: 16),
            TextField(
              controller: pwCtrl,
              obscureText: obscure,
              autofocus: true,
              style: const TextStyle(color: Colors.white),
              decoration: InputDecoration(
                labelText: 'パスワード',
                labelStyle: const TextStyle(color: Colors.white38),
                filled: true,
                fillColor: Colors.white.withValues(alpha: 0.05),
                border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: BorderSide.none),
                suffixIcon: IconButton(
                  icon: Icon(
                      obscure ? Icons.visibility_off : Icons.visibility,
                      color: Colors.white38, size: 18),
                  onPressed: () => setD(() => obscure = !obscure),
                ),
              ),
              onSubmitted: (_) async {
                final ok = await provider.activateDeveloperMode(pwCtrl.text);
                if (!sctx.mounted) return;
                if (ok) {
                  Navigator.pop(sctx);
                  _showDeveloperModeScreen(ctx, provider);
                } else {
                  ScaffoldMessenger.of(sctx).showSnackBar(
                    const SnackBar(content: Text('パスワードが違います'),
                        backgroundColor: Colors.redAccent),
                  );
                }
              },
            ),
          ]),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dctx),
              child: const Text('キャンセル', style: TextStyle(color: Colors.white54)),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFFBA68C8)),
              onPressed: () async {
                final ok = await provider.activateDeveloperMode(pwCtrl.text);
                if (!dctx.mounted) return;
                if (ok) {
                  Navigator.pop(dctx);
                  _showDeveloperModeScreen(ctx, provider);
                } else {
                  ScaffoldMessenger.of(dctx).showSnackBar(
                    const SnackBar(content: Text('パスワードが違います'),
                        backgroundColor: Colors.redAccent),
                  );
                }
              },
              child: const Text('認証', style: TextStyle(color: Colors.white)),
            ),
          ],
        ),
      ),
    );
  }

  /// 開発者モードのメイン画面
  void _showDeveloperModeScreen(BuildContext ctx, MindMapProvider provider) {
    final apiKeyCtrl = TextEditingController(
        text: provider.globalGeminiApiKey ?? '');
    final emailCtrl = TextEditingController(text: provider.inquiryEmail);

    showDialog(
      context: ctx,
      barrierDismissible: false,
      builder: (dctx) => StatefulBuilder(
        builder: (sctx, setD) {
          List<Map<String, dynamic>> allGroups = [];
          bool loadingGroups = false;
          String? groupsError;

          return AlertDialog(
            backgroundColor: const Color(0xFF0D0D1A),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            title: Row(children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: const Color(0xFFBA68C8).withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: const Color(0xFFBA68C8).withValues(alpha: 0.5)),
                ),
                child: const Text('DEVELOPER', style: TextStyle(
                    color: Color(0xFFBA68C8), fontSize: 11,
                    fontWeight: FontWeight.w700, letterSpacing: 1.5)),
              ),
              const SizedBox(width: 10),
              const Text('開発者モード', style: TextStyle(color: Colors.white, fontSize: 16)),
              const Spacer(),
              IconButton(
                icon: const Icon(Icons.close, color: Colors.white54, size: 20),
                onPressed: () {
                  provider.deactivateDeveloperMode();
                  Navigator.pop(dctx);
                },
              ),
            ]),
            content: SizedBox(
              width: 420,
              height: 520,
              child: SingleChildScrollView(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  // ── グローバルAPIキー ──
                  _devSection('AI APIキー設定（全ユーザー共通）',
                      Icons.vpn_key_rounded, const Color(0xFF43B97F)),
                  const SizedBox(height: 8),
                  TextField(
                    controller: apiKeyCtrl,
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                    decoration: InputDecoration(
                      hintText: 'Gemini APIキーを入力',
                      hintStyle: const TextStyle(color: Colors.white24),
                      filled: true,
                      fillColor: Colors.white.withValues(alpha: 0.05),
                      border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide: BorderSide.none),
                      contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 10),
                    ),
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF43B97F),
                          padding: const EdgeInsets.symmetric(vertical: 10)),
                      icon: const Icon(Icons.save_rounded, size: 16),
                      label: const Text('保存して全ユーザーに反映'),
                      onPressed: () async {
                        await provider.setGlobalGeminiApiKey(apiKeyCtrl.text);
                        if (!sctx.mounted) return;
                        ScaffoldMessenger.of(sctx).showSnackBar(
                          const SnackBar(content: Text('グローバルAPIキーを保存しました'),
                              backgroundColor: Color(0xFF43B97F)),
                        );
                      },
                    ),
                  ),

                  const SizedBox(height: 20),

                  // ── 問い合わせ先メール ──
                  _devSection('問い合わせ先メールアドレス',
                      Icons.email_rounded, const Color(0xFF4FC3F7)),
                  const SizedBox(height: 8),
                  TextField(
                    controller: emailCtrl,
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                    keyboardType: TextInputType.emailAddress,
                    decoration: InputDecoration(
                      hintText: 'example@email.com',
                      hintStyle: const TextStyle(color: Colors.white24),
                      filled: true,
                      fillColor: Colors.white.withValues(alpha: 0.05),
                      border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide: BorderSide.none),
                      contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 10),
                    ),
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF4FC3F7),
                          padding: const EdgeInsets.symmetric(vertical: 10)),
                      icon: const Icon(Icons.save_rounded, size: 16,
                          color: Colors.black87),
                      label: const Text('保存',
                          style: TextStyle(color: Colors.black87)),
                      onPressed: () async {
                        await provider.setInquiryEmail(emailCtrl.text);
                        if (!sctx.mounted) return;
                        ScaffoldMessenger.of(sctx).showSnackBar(
                          const SnackBar(content: Text('メールアドレスを保存しました'),
                              backgroundColor: Color(0xFF4FC3F7)),
                        );
                      },
                    ),
                  ),

                  const SizedBox(height: 20),

                  // ── 全ノードアクセス ──
                  _devSection('全ユーザーのデータ管理',
                      Icons.admin_panel_settings_rounded,
                      const Color(0xFFFF6B6B)),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF2A1A1A),
                          side: const BorderSide(
                              color: Color(0xFFFF6B6B), width: 1),
                          padding: const EdgeInsets.symmetric(vertical: 10)),
                      icon: const Icon(Icons.cloud_download_rounded,
                          size: 16, color: Color(0xFFFF6B6B)),
                      label: const Text('全グループのデータを表示',
                          style: TextStyle(color: Color(0xFFFF6B6B))),
                      onPressed: () {
                        Navigator.pop(dctx);
                        _showAdminDataScreen(ctx, provider);
                      },
                    ),
                  ),

                  const SizedBox(height: 20),

                  // ── 問い合わせ受信箱 ──
                  _devSection('問い合わせ受信箱',
                      Icons.inbox_rounded, const Color(0xFFFFB347)),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF1A1A0D),
                          side: const BorderSide(
                              color: Color(0xFFFFB347), width: 1),
                          padding: const EdgeInsets.symmetric(vertical: 10)),
                      icon: const Icon(Icons.mail_rounded,
                          size: 16, color: Color(0xFFFFB347)),
                      label: const Text('受信箱を開く（問い合わせ一覧）',
                          style: TextStyle(color: Color(0xFFFFB347))),
                      onPressed: () {
                        Navigator.pop(dctx);
                        showDialog(
                          context: ctx,
                          builder: (_) => _DevInboxDialog(provider: provider),
                        );
                      },
                    ),
                  ),
                ]),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _devSection(String title, IconData icon, Color color) {
    return Row(children: [
      Icon(icon, color: color, size: 16),
      const SizedBox(width: 6),
      Text(title, style: TextStyle(
          color: color, fontSize: 13, fontWeight: FontWeight.w600)),
    ]);
  }

  /// 管理者：全グループのデータ閲覧・削除画面
  void _showAdminDataScreen(BuildContext ctx, MindMapProvider provider) {
    showDialog(
      context: ctx,
      barrierDismissible: false,
      builder: (dctx) => StatefulBuilder(
        builder: (sctx, setD) {
          List<Map<String, dynamic>>? groups;
          List<Map<String, dynamic>>? selectedGroupPages;
          String? selectedGroupId;
          bool loading = false;
          String? error;

          WidgetsBinding.instance.addPostFrameCallback((_) async {
            if (groups == null && !loading) {
              setD(() => loading = true);
              try {
                final result = await provider.fetchAllGroups();
                setD(() {
                  groups = result;
                  loading = false;
                });
              } catch (e) {
                setD(() {
                  error = e.toString();
                  loading = false;
                });
              }
            }
          });

          return AlertDialog(
            backgroundColor: const Color(0xFF0D0D1A),
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16)),
            title: Row(children: [
              const Icon(Icons.admin_panel_settings_rounded,
                  color: Color(0xFFFF6B6B), size: 20),
              const SizedBox(width: 8),
              const Text('全データ管理',
                  style: TextStyle(color: Colors.white, fontSize: 16)),
              const Spacer(),
              IconButton(
                icon: const Icon(Icons.close, color: Colors.white54, size: 20),
                onPressed: () => Navigator.pop(dctx),
              ),
            ]),
            content: SizedBox(
              width: 440,
              height: 480,
              child: loading
                  ? const Center(
                      child: CircularProgressIndicator(
                          color: Color(0xFFFF6B6B)))
                  : error != null
                      ? Center(
                          child: Text(error!,
                              style: const TextStyle(
                                  color: Colors.redAccent, fontSize: 12)))
                      : groups == null || groups!.isEmpty
                          ? const Center(
                              child: Text('グループが見つかりません',
                                  style: TextStyle(color: Colors.white54)))
                          : Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('グループ数: ${groups!.length}',
                                    style: const TextStyle(
                                        color: Colors.white54, fontSize: 12)),
                                const SizedBox(height: 8),
                                Expanded(
                                  child: ListView.builder(
                                    itemCount: groups!.length,
                                    itemBuilder: (_, i) {
                                      final g = groups![i];
                                      final gId = g['groupId'] as String;
                                      final updateTime =
                                          g['updateTime'] as String?;
                                      final dt = updateTime != null
                                          ? DateTime.tryParse(updateTime)
                                              ?.toLocal()
                                          : null;
                                      final dtStr = dt != null
                                          ? '${dt.year}/${dt.month.toString().padLeft(2,'0')}/${dt.day.toString().padLeft(2,'0')} ${dt.hour.toString().padLeft(2,'0')}:${dt.minute.toString().padLeft(2,'0')}'
                                          : '不明';
                                      return Container(
                                        margin: const EdgeInsets.only(bottom: 6),
                                        decoration: BoxDecoration(
                                          color: Colors.white.withValues(
                                              alpha: 0.05),
                                          borderRadius:
                                              BorderRadius.circular(8),
                                          border: Border.all(
                                              color: Colors.white.withValues(
                                                  alpha: 0.08)),
                                        ),
                                        child: ListTile(
                                          dense: true,
                                          leading: const Icon(
                                              Icons.folder_rounded,
                                              color: Color(0xFFFFB347),
                                              size: 18),
                                          title: Text(gId,
                                              style: const TextStyle(
                                                  color: Colors.white,
                                                  fontSize: 13,
                                                  fontFamily: 'monospace')),
                                          subtitle: Text('最終更新: $dtStr',
                                              style: const TextStyle(
                                                  color: Colors.white38,
                                                  fontSize: 11)),
                                          trailing: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              IconButton(
                                                icon: const Icon(
                                                    Icons.visibility_rounded,
                                                    color: Colors.white54,
                                                    size: 18),
                                                tooltip: 'ページを表示',
                                                onPressed: () async {
                                                  final pages = await provider
                                                      .fetchGroupPages(gId);
                                                  if (!sctx.mounted) return;
                                                  _showGroupPagesDialog(
                                                      sctx, provider, gId,
                                                      pages);
                                                },
                                              ),
                                            ],
                                          ),
                                        ),
                                      );
                                    },
                                  ),
                                ),
                              ],
                            ),
            ),
          );
        },
      ),
    );
  }

  /// 管理者：指定グループのページ一覧
  void _showGroupPagesDialog(BuildContext ctx, MindMapProvider provider,
      String groupId, List<Map<String, dynamic>> pages) {
    showDialog(
      context: ctx,
      builder: (dctx) => StatefulBuilder(
        builder: (sctx, setD) => AlertDialog(
          backgroundColor: const Color(0xFF12121F),
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16)),
          title: Row(children: [
            const Icon(Icons.folder_open_rounded,
                color: Color(0xFFFFB347), size: 20),
            const SizedBox(width: 8),
            Expanded(
              child: Text('グループ: $groupId',
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 14,
                      fontFamily: 'monospace'),
                  overflow: TextOverflow.ellipsis),
            ),
          ]),
          content: SizedBox(
            width: 400,
            height: 380,
            child: pages.isEmpty
                ? const Center(
                    child: Text('ページがありません',
                        style: TextStyle(color: Colors.white54)))
                : ListView.builder(
                    itemCount: pages.length,
                    itemBuilder: (_, i) {
                      final p = pages[i];
                      final updateTime = p['updateTime'] as String?;
                      final dt = updateTime != null
                          ? DateTime.tryParse(updateTime)?.toLocal()
                          : null;
                      final dtStr = dt != null
                          ? '${dt.year}/${dt.month.toString().padLeft(2,'0')}/${dt.day.toString().padLeft(2,'0')} ${dt.hour.toString().padLeft(2,'0')}:${dt.minute.toString().padLeft(2,'0')}'
                          : '不明';
                      return Container(
                        margin: const EdgeInsets.only(bottom: 6),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.05),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                              color: Colors.white.withValues(alpha: 0.08)),
                        ),
                        child: ListTile(
                          dense: true,
                          leading: const Icon(Icons.map_rounded,
                              color: Color(0xFF6C63FF), size: 18),
                          title: Text(
                              p['pageName'] as String? ?? '(名前なし)',
                              style: const TextStyle(
                                  color: Colors.white, fontSize: 13)),
                          subtitle: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('ノード数: ${p['nodeCount']}',
                                  style: const TextStyle(
                                      color: Colors.white38, fontSize: 11)),
                              Text('最終更新: $dtStr',
                                  style: const TextStyle(
                                      color: Colors.white38, fontSize: 11)),
                            ],
                          ),
                          isThreeLine: true,
                          trailing: IconButton(
                            icon: const Icon(Icons.delete_rounded,
                                color: Colors.redAccent, size: 18),
                            tooltip: '削除',
                            onPressed: () async {
                              final confirm = await showDialog<bool>(
                                context: sctx,
                                builder: (c) => AlertDialog(
                                  backgroundColor: const Color(0xFF2A2A3E),
                                  title: const Text('削除確認',
                                      style: TextStyle(color: Colors.white)),
                                  content: Text(
                                      "「${p['pageName']}」を削除しますか？\nこの操作は取り消せません。",
                                      style: const TextStyle(
                                          color: Colors.white70)),
                                  actions: [
                                    TextButton(
                                        onPressed: () =>
                                            Navigator.pop(c, false),
                                        child: const Text('キャンセル')),
                                    ElevatedButton(
                                      style: ElevatedButton.styleFrom(
                                          backgroundColor: Colors.redAccent),
                                      onPressed: () =>
                                          Navigator.pop(c, true),
                                      child: const Text('削除'),
                                    ),
                                  ],
                                ),
                              );
                              if (confirm != true) return;
                              final ok = await provider.adminDeletePage(
                                  groupId, p['pageId'] as String);
                              if (!sctx.mounted) return;
                              if (ok) {
                                setD(() => pages.removeAt(i));
                                ScaffoldMessenger.of(sctx).showSnackBar(
                                  const SnackBar(
                                      content: Text('削除しました'),
                                      backgroundColor:
                                          Color(0xFF43B97F)),
                                );
                              } else {
                                ScaffoldMessenger.of(sctx).showSnackBar(
                                  const SnackBar(
                                      content: Text('削除に失敗しました'),
                                      backgroundColor: Colors.redAccent),
                                );
                              }
                            },
                          ),
                        ),
                      );
                    },
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dctx),
              child: const Text('閉じる',
                  style: TextStyle(color: Colors.white54)),
            ),
          ],
        ),
      ),
    );
  }



  // ─── ノード検索・置換 ──────────────────────────────────────────────────────

  void _performSearch(String query, MindMapProvider provider) {
    final q = query.toLowerCase();
    if (q.isEmpty) {
      setState(() { _searchResultIds = []; _searchResultIndex = 0; });
      return;
    }
    final hits = provider.nodes.values
        .where((n) =>
            n.title.toLowerCase().contains(q) ||
            (n.memoText ?? '').toLowerCase().contains(q))
        .map((n) => n.id)
        .toList();
    setState(() {
      _searchQuery = query;
      _searchResultIds = hits;
      _searchResultIndex = 0;
    });
    if (hits.isNotEmpty) _navigateToSearchResult(0, provider);
  }

  void _navigateToSearchResult(int index, MindMapProvider provider) {
    if (_searchResultIds.isEmpty) return;
    final node = provider.nodes[_searchResultIds[index]];
    if (node == null) return;
    setState(() => _searchResultIndex = index);
    _ctrlFor(provider.currentPage.id).value =
        _matrixFor(node.position, _percentToScale(_scalePercent));
  }

  void _replaceCurrentResult(MindMapProvider provider) {
    if (_searchResultIds.isEmpty) return;
    final query = _searchQuery;
    final replacement = _replaceCtrl.text;
    if (query.isEmpty) return;
    final id = _searchResultIds[_searchResultIndex];
    final node = provider.nodes[id];
    if (node == null) return;
    // タイトルの置換
    if (node.title.toLowerCase().contains(query.toLowerCase())) {
      final newTitle = node.title.replaceAll(
          RegExp(RegExp.escape(query), caseSensitive: false), replacement);
      provider.updateNodeTitle(id, newTitle);
    }
    // メモの置換
    final memo = node.memoText ?? '';
    if (memo.toLowerCase().contains(query.toLowerCase())) {
      final newMemo = memo.replaceAll(
          RegExp(RegExp.escape(query), caseSensitive: false), replacement);
      provider.updateNodeMemo(id, newMemo);
    }
    // 置換後に再検索
    _performSearch(_searchCtrl.text, provider);
  }

  void _replaceAllResults(MindMapProvider provider) {
    if (_searchResultIds.isEmpty) return;
    final query = _searchQuery;
    final replacement = _replaceCtrl.text;
    if (query.isEmpty) return;
    final pattern = RegExp(RegExp.escape(query), caseSensitive: false);
    for (final id in List.of(_searchResultIds)) {
      final node = provider.nodes[id];
      if (node == null) continue;
      if (node.title.toLowerCase().contains(query.toLowerCase())) {
        provider.updateNodeTitle(id, node.title.replaceAll(pattern, replacement));
      }
      final memo = node.memoText ?? '';
      if (memo.toLowerCase().contains(query.toLowerCase())) {
        provider.updateNodeMemo(id, memo.replaceAll(pattern, replacement));
      }
    }
    // 全置換後に再検索（結果は0件になるはず）
    _performSearch(_searchCtrl.text, provider);
  }

  Widget _buildSearchPanel(MindMapProvider provider) {
    final count = _searchResultIds.length;
    final current = count > 0 ? _searchResultIndex + 1 : 0;
    const panelColor = Color(0xFF1E1E2E);
    const borderColor = Colors.white12;
    return Positioned(
      top: 12,
      right: 16,
      child: Material(
        color: Colors.transparent,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: panelColor,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: borderColor),
            boxShadow: [
              BoxShadow(
                  color: Colors.black.withValues(alpha: 0.4), blurRadius: 12)
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // ── 検索行 ──
              Row(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.search, color: Colors.white54, size: 16),
                const SizedBox(width: 6),
                SizedBox(
                  width: 180,
                  child: TextField(
                    controller: _searchCtrl,
                    focusNode: _searchFocusNode,
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                    decoration: const InputDecoration(
                      hintText: 'タイトル・メモを検索',
                      hintStyle: TextStyle(color: Colors.white38, fontSize: 12),
                      isDense: true,
                      border: InputBorder.none,
                      contentPadding: EdgeInsets.zero,
                    ),
                    onChanged: (v) => _performSearch(v, provider),
                    onSubmitted: (_) {
                      if (count > 0) {
                        _navigateToSearchResult(
                            (_searchResultIndex + 1) % count, provider);
                      }
                    },
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  count > 0 ? '$current / $count' : '0件',
                  style: TextStyle(
                      color: count > 0 ? Colors.white70 : Colors.white38,
                      fontSize: 11),
                ),
                const SizedBox(width: 2),
                IconButton(
                  icon: const Icon(Icons.keyboard_arrow_up,
                      color: Colors.white54, size: 16),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
                  tooltip: '前へ',
                  onPressed: count > 0
                      ? () => _navigateToSearchResult(
                          (_searchResultIndex - 1 + count) % count, provider)
                      : null,
                ),
                IconButton(
                  icon: const Icon(Icons.keyboard_arrow_down,
                      color: Colors.white54, size: 16),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
                  tooltip: '次へ',
                  onPressed: count > 0
                      ? () => _navigateToSearchResult(
                          (_searchResultIndex + 1) % count, provider)
                      : null,
                ),
                // 置換トグルボタン
                IconButton(
                  icon: Icon(
                    _searchReplaceExpanded
                        ? Icons.expand_less
                        : Icons.find_replace_rounded,
                    color: _searchReplaceExpanded
                        ? const Color(0xFF6C63FF)
                        : Colors.white38,
                    size: 16,
                  ),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
                  tooltip: '置換',
                  onPressed: () => setState(
                      () => _searchReplaceExpanded = !_searchReplaceExpanded),
                ),
                IconButton(
                  icon: const Icon(Icons.close, color: Colors.white38, size: 14),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
                  onPressed: () {
                    setState(() {
                      _searchVisible = false;
                      _searchReplaceExpanded = false;
                      _searchResultIds = [];
                    });
                    _keyboardFocusNode.requestFocus();
                  },
                ),
              ]),
              // ── 置換行（展開時のみ）──
              if (_searchReplaceExpanded) ...[
                const SizedBox(height: 6),
                Container(
                  height: 1,
                  color: Colors.white12,
                  margin: const EdgeInsets.symmetric(horizontal: 2),
                ),
                const SizedBox(height: 6),
                Row(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.edit_rounded, color: Colors.white38, size: 16),
                  const SizedBox(width: 6),
                  SizedBox(
                    width: 180,
                    child: TextField(
                      controller: _replaceCtrl,
                      focusNode: _replaceFocusNode,
                      style: const TextStyle(color: Colors.white, fontSize: 13),
                      decoration: const InputDecoration(
                        hintText: '置換後のテキスト',
                        hintStyle:
                            TextStyle(color: Colors.white38, fontSize: 12),
                        isDense: true,
                        border: InputBorder.none,
                        contentPadding: EdgeInsets.zero,
                      ),
                      onSubmitted: (_) => _replaceCurrentResult(provider),
                    ),
                  ),
                  const SizedBox(width: 6),
                  // 1件置換
                  GestureDetector(
                    onTap: count > 0 ? () => _replaceCurrentResult(provider) : null,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: count > 0
                            ? const Color(0xFF6C63FF).withValues(alpha: 0.2)
                            : Colors.white.withValues(alpha: 0.05),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                            color: count > 0
                                ? const Color(0xFF6C63FF).withValues(alpha: 0.5)
                                : Colors.white12),
                      ),
                      child: Text('置換',
                          style: TextStyle(
                              color: count > 0
                                  ? const Color(0xFF6C63FF)
                                  : Colors.white24,
                              fontSize: 11,
                              fontWeight: FontWeight.w600)),
                    ),
                  ),
                  const SizedBox(width: 6),
                  // 全て置換
                  GestureDetector(
                    onTap: count > 0 ? () => _replaceAllResults(provider) : null,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: count > 0
                            ? Colors.amber.withValues(alpha: 0.15)
                            : Colors.white.withValues(alpha: 0.05),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                            color: count > 0
                                ? Colors.amber.withValues(alpha: 0.5)
                                : Colors.white12),
                      ),
                      child: Text('全て置換',
                          style: TextStyle(
                              color: count > 0 ? Colors.amber : Colors.white24,
                              fontSize: 11,
                              fontWeight: FontWeight.w600)),
                    ),
                  ),
                ]),
              ],
            ],
          ),
        ),
      ),
    );
  }

  void _autoSyncCurrentPage(
      BuildContext context, MindMapProvider provider) async {
    if (!provider.isSyncEnabled) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('同期グループに参加してください'),
        backgroundColor: Colors.redAccent,
        duration: Duration(seconds: 2),
      ));
      return;
    }
    final result = await provider.autoSyncCurrentPage();
    if (!mounted) return;
    switch (result) {
      case 'downloaded':
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('「${provider.currentPage.name}」をクラウドから更新しました'),
          backgroundColor: const Color(0xFF43B97F),
          duration: const Duration(seconds: 2),
        ));
      case 'up_to_date':
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('最新の状態です'),
          duration: Duration(seconds: 1),
        ));
      case 'not_synced':
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('クラウドにアップロードされていないマップです'),
          duration: Duration(seconds: 2),
        ));
      default:
        final msg = result.startsWith('error:') ? result.substring(6) : result;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('同期エラー: $msg'),
          backgroundColor: Colors.redAccent,
        ));
    }
  }

  void _deleteCurrentPageDialog(
      BuildContext context, MindMapProvider provider) {
    if (provider.pages.length <= 1) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('最後のマップは削除できません'),
        backgroundColor: Colors.redAccent,
        duration: Duration(seconds: 2),
      ));
      return;
    }
    final name = provider.currentPage.name;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF2A2A3E),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        title: const Text('マップを削除',
            style: TextStyle(color: Colors.white, fontSize: 16)),
        content: Text('「$name」を削除しますか？\nこの操作は元に戻せません。',
            style: const TextStyle(color: Colors.white70, fontSize: 14)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('キャンセル',
                style: TextStyle(color: Colors.white54)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
                backgroundColor: Colors.redAccent,
                padding: const EdgeInsets.symmetric(
                    horizontal: 20, vertical: 10)),
            onPressed: () {
              Navigator.pop(ctx);
              provider.deletePage(provider.currentPageIndex);
            },
            child: const Text('削除',
                style: TextStyle(
                    color: Colors.white, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
  }

  void _syncCurrentPageToCloud(MindMapProvider provider) async {
    if (!provider.isSyncEnabled) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('同期グループに参加してください'),
          backgroundColor: Colors.redAccent,
        ));
      }
      return;
    }
    try {
      await provider.syncCurrentPageToCloud();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('「${provider.currentPage.name}」をアップロードしました'),
          backgroundColor: const Color(0xFF43B97F),
          duration: const Duration(seconds: 2),
        ));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('アップロードエラー: $e'),
          backgroundColor: Colors.redAccent,
        ));
      }
    }
  }

  void _showCloudDownloadDialog(BuildContext ctx, MindMapProvider provider) async {
    if (!provider.isSyncEnabled) {
      if (mounted) {
        ScaffoldMessenger.of(ctx).showSnackBar(const SnackBar(
          content: Text('同期グループに参加してください'),
          backgroundColor: Colors.redAccent,
        ));
      }
      return;
    }
    // ローディング表示
    showDialog(
      context: ctx,
      barrierDismissible: false,
      builder: (_) => const Center(child: CircularProgressIndicator(
          valueColor: AlwaysStoppedAnimation<Color>(Color(0xFF4FC3F7)))),
    );
    try {
      final cloudPages = await provider.fetchCloudPageList();
      if (mounted) Navigator.pop(ctx); // ローディング閉じる
      if (cloudPages.isEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(ctx).showSnackBar(const SnackBar(
            content: Text('クラウドにページがありません'),
            backgroundColor: Color(0xFFFFB347),
          ));
        }
        return;
      }
      if (!mounted) return;
      // 各ページの容量をJSONベースで先に算出（同期）
      final Map<String, int> sizeMap = {
        for (final p in cloudPages) p.id: provider.calculatePageSizeBytes(p),
      };
      // 添付ファイルを含む正確なサイズを非同期で取得
      final Map<String, bool> sizeFetching = {
        for (final p in cloudPages) p.id: true,
      };
      final selected = <String>{};
      // 削除モードフラグ
      bool deleteMode = false;
      late StateSetter setDStateRef;
      // バックグラウンドで実サイズ取得
      for (final p in cloudPages) {
        provider.fetchCloudPageSizeBytes(p).then((bytes) {
          sizeMap[p.id] = bytes;
          sizeFetching[p.id] = false;
          try { setDStateRef(() {}); } catch (_) {}
        }).catchError((_) {
          sizeFetching[p.id] = false;
          try { setDStateRef(() {}); } catch (_) {}
        });
      }
      showDialog(
        context: ctx,
        builder: (dctx) => StatefulBuilder(builder: (dctx, setDState) {
          setDStateRef = setDState;
          // 合計サイズ
          int totalSelectedBytes = 0;
          for (final id in selected) {
            totalSelectedBytes += sizeMap[id] ?? 0;
          }
          return AlertDialog(
            backgroundColor: const Color(0xFF2A2A3E),
            title: Row(children: [
              Icon(
                deleteMode
                    ? Icons.delete_forever_rounded
                    : Icons.cloud_download_rounded,
                color: deleteMode ? Colors.redAccent : const Color(0xFF4FC3F7),
                size: 20,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  deleteMode ? 'クラウドから削除' : 'クラウドからダウンロード',
                  style: const TextStyle(color: Colors.white, fontSize: 14),
                ),
              ),
              // 削除モードトグルスイッチ
              GestureDetector(
                onTap: () => setDState(() => deleteMode = !deleteMode),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: deleteMode
                        ? Colors.redAccent.withValues(alpha: 0.2)
                        : Colors.white.withValues(alpha: 0.06),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: deleteMode
                          ? Colors.redAccent.withValues(alpha: 0.6)
                          : Colors.white24,
                      width: 1,
                    ),
                  ),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Icon(
                      deleteMode
                          ? Icons.delete_outline_rounded
                          : Icons.delete_outline_rounded,
                      size: 12,
                      color: deleteMode
                          ? Colors.redAccent
                          : Colors.white54,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      deleteMode ? '削除モード' : '削除モード',
                      style: TextStyle(
                        color: deleteMode
                            ? Colors.redAccent
                            : Colors.white54,
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ]),
                ),
              ),
            ]),
            content: SizedBox(
              width: 340,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                // 合計サイズ表示
                if (selected.isNotEmpty) ...[
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: (deleteMode
                              ? Colors.redAccent
                              : const Color(0xFF4FC3F7))
                          .withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(children: [
                      Icon(
                        Icons.data_usage_rounded,
                        size: 12,
                        color: deleteMode
                            ? Colors.redAccent
                            : const Color(0xFF4FC3F7),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '選択合計: ${MindMapProvider.formatBytes(totalSelectedBytes)}'
                        ' (${selected.length}件)',
                        style: TextStyle(
                          color: deleteMode
                              ? Colors.redAccent
                              : const Color(0xFF4FC3F7),
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ]),
                  ),
                  const SizedBox(height: 6),
                ],
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 360),
                  child: ListView(
                    shrinkWrap: true,
                    children: cloudPages.map((p) {
                      final isSelected = selected.contains(p.id);
                      final isLocal =
                          provider.pages.any((lp) => lp.id == p.id);
                      final bytes = sizeMap[p.id] ?? 0;
                      final fetching = sizeFetching[p.id] ?? false;
                      final sizeText = fetching
                          ? '${MindMapProvider.formatBytes(bytes)}…'
                          : MindMapProvider.formatBytes(bytes);
                      return CheckboxListTile(
                        value: isSelected,
                        activeColor: deleteMode
                            ? Colors.redAccent
                            : const Color(0xFF4FC3F7),
                        title: Text(p.name,
                            style: const TextStyle(
                                color: Colors.white, fontSize: 13)),
                        subtitle: Row(children: [
                          Text(
                            '${p.nodes.length}ノード',
                            style: const TextStyle(
                                color: Colors.white38, fontSize: 10),
                          ),
                          const Text(' · ',
                              style: TextStyle(
                                  color: Colors.white24, fontSize: 10)),
                          Icon(Icons.data_usage_rounded,
                              size: 9, color: Colors.white38),
                          const SizedBox(width: 2),
                          Text(
                            sizeText,
                            style: const TextStyle(
                                color: Colors.white54,
                                fontSize: 10,
                                fontWeight: FontWeight.w600),
                          ),
                          if (isLocal) ...[
                            const Text(' · ',
                                style: TextStyle(
                                    color: Colors.white24, fontSize: 10)),
                            Text(
                              deleteMode
                                  ? 'ローカルにも存在'
                                  : 'ローカルに存在',
                              style: const TextStyle(
                                  color: Color(0xFFFFB347),
                                  fontSize: 10,
                                  fontWeight: FontWeight.w500),
                            ),
                          ],
                        ]),
                        onChanged: (v) {
                          setDState(() {
                            if (v == true) { selected.add(p.id); }
                            else { selected.remove(p.id); }
                          });
                        },
                      );
                    }).toList(),
                  ),
                ),
              ]),
            ),
            actions: [
              TextButton(
                onPressed: () {
                  setDState(() {
                    if (selected.length == cloudPages.length) {
                      selected.clear();
                    } else {
                      selected.addAll(cloudPages.map((p) => p.id));
                    }
                  });
                },
                child: Text(
                    selected.length == cloudPages.length ? '全解除' : '全選択',
                    style: const TextStyle(color: Colors.white54)),
              ),
              TextButton(
                  onPressed: () => Navigator.pop(dctx),
                  child: const Text('キャンセル',
                      style: TextStyle(color: Colors.white54))),
              ElevatedButton.icon(
                onPressed: selected.isEmpty
                    ? null
                    : () async {
                        if (deleteMode) {
                          // 削除確認ダイアログ
                          final confirm = await showDialog<bool>(
                            context: dctx,
                            builder: (cctx) => AlertDialog(
                              backgroundColor: const Color(0xFF2A2A3E),
                              title: const Text('クラウドから削除',
                                  style: TextStyle(
                                      color: Colors.white, fontSize: 14)),
                              content: Text(
                                '選択した ${selected.length} 件のマップを'
                                'クラウドから削除します。\n'
                                'ローカルには影響しません。\n'
                                'この操作は取り消せません。',
                                style: const TextStyle(
                                    color: Colors.white70, fontSize: 13),
                              ),
                              actions: [
                                TextButton(
                                  onPressed: () =>
                                      Navigator.pop(cctx, false),
                                  child: const Text('キャンセル',
                                      style: TextStyle(
                                          color: Colors.white54)),
                                ),
                                ElevatedButton(
                                  style: ElevatedButton.styleFrom(
                                      backgroundColor: Colors.redAccent),
                                  onPressed: () =>
                                      Navigator.pop(cctx, true),
                                  child: const Text('削除する'),
                                ),
                              ],
                            ),
                          );
                          if (confirm != true) return;
                          Navigator.pop(dctx);
                          try {
                            await provider
                                .deleteCloudPages(selected.toList());
                            if (mounted) {
                              ScaffoldMessenger.of(context)
                                  .showSnackBar(SnackBar(
                                content: Text(
                                    '${selected.length}件をクラウドから削除しました'),
                                backgroundColor: Colors.redAccent,
                                duration: const Duration(seconds: 2),
                              ));
                            }
                          } catch (e) {
                            if (mounted) {
                              ScaffoldMessenger.of(context)
                                  .showSnackBar(SnackBar(
                                content: Text('削除エラー: $e'),
                                backgroundColor: Colors.redAccent,
                              ));
                            }
                          }
                        } else {
                          Navigator.pop(dctx);
                          try {
                            await provider.downloadFromCloud(
                                cloudPages, selected.toList());
                            if (mounted) {
                              ScaffoldMessenger.of(context)
                                  .showSnackBar(SnackBar(
                                content: Text(
                                    '${selected.length}ページをダウンロードしました'),
                                backgroundColor: const Color(0xFF43B97F),
                                duration: const Duration(seconds: 2),
                              ));
                            }
                          } catch (e) {
                            if (mounted) {
                              ScaffoldMessenger.of(context)
                                  .showSnackBar(SnackBar(
                                content: Text('ダウンロードエラー: $e'),
                                backgroundColor: Colors.redAccent,
                              ));
                            }
                          }
                        }
                      },
                icon: Icon(
                  deleteMode
                      ? Icons.delete_forever_rounded
                      : Icons.cloud_download_rounded,
                  size: 16,
                ),
                label: Text(deleteMode
                    ? '${selected.length}件 削除'
                    : '${selected.length}件 ダウンロード'),
                style: ElevatedButton.styleFrom(
                    backgroundColor: deleteMode
                        ? Colors.redAccent
                        : const Color(0xFF4FC3F7)),
              ),
            ],
          );
        }),
      );
    } catch (e) {
      if (mounted) Navigator.pop(ctx); // ローディング閉じる
      if (mounted) {
        ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(
          content: Text('クラウド接続エラー: $e'),
          backgroundColor: Colors.redAccent,
        ));
      }
    }
  }

  // ─── 範囲選択：他ページにコピー ──────────────────────────────────────────────

  void _showCopyToPageDialog(
      BuildContext context, MindMapProvider provider) {
    final pages = provider.pages;
    final currentIdx = provider.currentPageIndex;

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF2A2A3E),
        title: const Text('コピー先のページ',
            style: TextStyle(color: Colors.white, fontSize: 16)),
        content: SizedBox(
          width: 280,
          child: ListView.builder(
            shrinkWrap: true,
            itemCount: pages.length,
            itemBuilder: (_, i) {
              final isCurrent = i == currentIdx;
              return ListTile(
                leading: Icon(
                    isCurrent ? Icons.map : Icons.map_outlined,
                    color: isCurrent ? const Color(0xFF6C63FF) : Colors.white54,
                    size: 18),
                title: Text(
                    isCurrent ? '${pages[i].name}（現在のページ）' : pages[i].name,
                    style: TextStyle(
                        color: isCurrent ? const Color(0xFF6C63FF) : Colors.white,
                        fontSize: 14)),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10)),
                onTap: () {
                  Navigator.pop(ctx);
                  provider.copyNodesToPage(
                      Set.of(_rangeSelectedIds), i);
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                        content: Text(
                            '${_rangeSelectedIds.length} 個のノードを「${pages[i].name}」にコピーしました')),
                  );
                  setState(() {
                    _rangeSelectedIds.clear();
                    _rangeSelectMode = false;
                  });
                },
              );
            },
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('キャンセル',
                  style: TextStyle(color: Colors.white54))),
        ],
      ),
    );
  }
  // ─── ショートカット一覧ダイアログ（コマンド割り当て方式）────────────────────

  /// 変更可能なコマンドの定義
  /// id: 内部識別子, label: 表示名, defaultKey: デフォルトキー
  static const List<Map<String, String>> _commandDefs = [
    {'id': 'undo',          'label': '元に戻す',                    'defaultKey': 'Ctrl+Z'},
    {'id': 'redo',          'label': 'やり直す',                    'defaultKey': 'Ctrl+Y'},
    {'id': 'copy',          'label': 'コピー',                      'defaultKey': 'Ctrl+C'},
    {'id': 'paste',         'label': 'ペースト',                    'defaultKey': 'Ctrl+V'},
    {'id': 'selectAll',     'label': '全選択（ノード / 接続）',      'defaultKey': 'Ctrl+A'},
    {'id': 'group',         'label': 'グループ化 / 解除',           'defaultKey': 'Ctrl+G'},
    {'id': 'newNode',       'label': '新規ノード作成（即タイトル編集）', 'defaultKey': 'Ctrl+Shift+N'},
    {'id': 'openDrawer',    'label': 'マップ一覧を開く',            'defaultKey': 'Ctrl+Shift+E'},
    {'id': 'cloudUpload',   'label': 'クラウドにアップロード',       'defaultKey': 'Ctrl+S'},
    {'id': 'cloudDownload', 'label': 'クラウドからダウンロード',     'defaultKey': 'Ctrl+D'},
    {'id': 'editTitle',     'label': '選択ノードのタイトルを編集',   'defaultKey': 'F2'},
    {'id': 'editMemo',      'label': '選択ノードのメモを編集',       'defaultKey': 'F3'},
    {'id': 'delete',        'label': '選択したノード / 接続を削除',  'defaultKey': 'Delete'},
    {'id': 'cancelMode',    'label': '選択・モードをキャンセル',     'defaultKey': 'Esc'},
    {'id': 'scroll',        'label': 'キャンバスをスクロール',       'defaultKey': '↑↓←→（変更不可）'},
    {'id': 'switchMap',     'label': 'マップ 1〜9 に切り替え',       'defaultKey': 'Ctrl+1〜9（変更不可）'},
    {'id': 'ctrlSelect',    'label': 'ノード選択中 → 範囲選択モードへ', 'defaultKey': 'Ctrl 単押し（変更不可）'},
    {'id': 'multiSelect',   'label': 'ノード / 接続を複数選択',      'defaultKey': 'Ctrl+クリック（変更不可）'},
  ];

  /// 変更不可のコマンド（固定キー）
  static const Set<String> _fixedCommands = {
    'scroll', 'switchMap', 'ctrlSelect', 'multiSelect',
  };

  /// ユーザーがカスタマイズしたキー割り当て（commandId → キー文字列）
  final Map<String, String> _customKeyBindings = {};

  void _showShortcutsDialog(BuildContext ctx) {
    showDialog(
      context: ctx,
      builder: (dctx) => StatefulBuilder(builder: (dctx, setSt) {
        final hasCustom = _customKeyBindings.isNotEmpty;
        return AlertDialog(
          backgroundColor: const Color(0xFF1E1E32),
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(18),
              side: const BorderSide(color: Color(0xFF4FC3F7), width: 1)),
          title: Row(children: [
            const Icon(Icons.keyboard_rounded,
                color: Color(0xFF4FC3F7), size: 22),
            const SizedBox(width: 10),
            const Expanded(
              child: Text('ショートカット一覧',
                  style: TextStyle(color: Colors.white, fontSize: 16,
                      fontWeight: FontWeight.bold)),
            ),
            if (hasCustom)
              TextButton(
                onPressed: () {
                  setState(() => _customKeyBindings.clear());
                  setSt(() {});
                },
                child: const Text('全リセット',
                    style: TextStyle(color: Colors.redAccent, fontSize: 11)),
              ),
          ]),
          content: SizedBox(
            width: 460,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(ctx).size.height * 0.68),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // ヘッダー行
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Row(children: const [
                        Expanded(flex: 3, child: Text('コマンド',
                            style: TextStyle(color: Colors.white38, fontSize: 11,
                                fontWeight: FontWeight.w600))),
                        Expanded(flex: 2, child: Text('割り当てキー',
                            style: TextStyle(color: Colors.white38, fontSize: 11,
                                fontWeight: FontWeight.w600))),
                        SizedBox(width: 32),
                      ]),
                    ),
                    const Divider(color: Colors.white10),
                    ..._commandDefs.map((cmd) {
                      final id = cmd['id']!;
                      final label = cmd['label']!;
                      final defaultKey = cmd['defaultKey']!;
                      final currentKey = _customKeyBindings[id] ?? defaultKey;
                      final isFixed = _fixedCommands.contains(id);
                      final isCustom = _customKeyBindings.containsKey(id);

                      return Padding(
                        padding: const EdgeInsets.symmetric(vertical: 3),
                        child: Row(children: [
                          Expanded(
                            flex: 3,
                            child: Text(label,
                                style: TextStyle(
                                    color: isFixed
                                        ? Colors.white38
                                        : Colors.white70,
                                    fontSize: 12)),
                          ),
                          Expanded(
                            flex: 2,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 8, vertical: 4),
                              decoration: BoxDecoration(
                                color: isCustom
                                    ? const Color(0xFF6C63FF).withValues(alpha: 0.22)
                                    : Colors.white.withValues(alpha: 0.07),
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: isCustom
                                      ? const Color(0xFF6C63FF).withValues(alpha: 0.5)
                                      : Colors.white12,
                                ),
                              ),
                              child: Text(currentKey,
                                  style: TextStyle(
                                      color: isFixed
                                          ? Colors.white24
                                          : isCustom
                                              ? const Color(0xFF4FC3F7)
                                              : Colors.white70,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      fontFamily: 'monospace')),
                            ),
                          ),
                          const SizedBox(width: 4),
                          // 編集/リセットボタン
                          SizedBox(
                            width: 28,
                            child: isFixed
                                ? const SizedBox.shrink()
                                : isCustom
                                    ? IconButton(
                                        padding: EdgeInsets.zero,
                                        iconSize: 16,
                                        icon: const Icon(Icons.restart_alt_rounded,
                                            color: Colors.redAccent),
                                        tooltip: 'デフォルトに戻す',
                                        onPressed: () {
                                          setState(() =>
                                              _customKeyBindings.remove(id));
                                          setSt(() {});
                                        },
                                      )
                                    : IconButton(
                                        padding: EdgeInsets.zero,
                                        iconSize: 16,
                                        icon: const Icon(Icons.edit_rounded,
                                            color: Colors.white30),
                                        tooltip: 'キーを変更',
                                        onPressed: () {
                                          _showKeyBindingEditor(
                                              dctx, id, label, defaultKey,
                                              currentKey, (newKey) {
                                            setState(() {
                                              if (newKey.isEmpty ||
                                                  newKey == defaultKey) {
                                                _customKeyBindings.remove(id);
                                              } else {
                                                _customKeyBindings[id] = newKey;
                                              }
                                            });
                                            setSt(() {});
                                          });
                                        },
                                      ),
                          ),
                        ]),
                      );
                    }),
                  ],
                ),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dctx),
              child: const Text('閉じる',
                  style: TextStyle(color: Colors.white54)),
            ),
          ],
        );
      }),
    );
  }

  /// キー割り当て編集ダイアログ
  void _showKeyBindingEditor(BuildContext ctx, String commandId,
      String commandLabel, String defaultKey, String currentKey,
      ValueChanged<String> onSave) {
    final ctrl = TextEditingController(text: currentKey);
    showDialog(
      context: ctx,
      builder: (dctx) => StatefulBuilder(builder: (dctx, setEd) {
        String? conflictMsg;

        /// 入力キーが他コマンドと重複していないかチェック
        /// 重複していれば「〇〇に使用中」メッセージを返す
        String? _checkConflict(String inputKey) {
          if (inputKey.isEmpty) return null;
          final normalized = inputKey.trim().toLowerCase();
          for (final cmd in _commandDefs) {
            final otherId = cmd['id']!;
            if (otherId == commandId) continue; // 自分自身はスキップ
            if (_fixedCommands.contains(otherId)) continue; // 変更不可はスキップ
            final otherKey = (_customKeyBindings[otherId] ?? cmd['defaultKey']!)
                .trim()
                .toLowerCase();
            if (otherKey == normalized) {
              return cmd['label']!;
            }
          }
          return null;
        }

        void tryToSave() {
          final inputKey = ctrl.text.trim();
          if (inputKey.isEmpty) {
            onSave('');
            Navigator.pop(dctx);
            return;
          }
          final conflict = _checkConflict(inputKey);
          if (conflict != null) {
            setEd(() => conflictMsg = conflict);
            return;
          }
          onSave(inputKey);
          Navigator.pop(dctx);
        }

        return AlertDialog(
          backgroundColor: const Color(0xFF2A2A3E),
          title: Row(children: [
            const Icon(Icons.keyboard_alt_rounded,
                color: Color(0xFF4FC3F7), size: 18),
            const SizedBox(width: 8),
            Expanded(
              child: Text(commandLabel,
                  style: const TextStyle(color: Colors.white, fontSize: 14,
                      fontWeight: FontWeight.bold)),
            ),
          ]),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('割り当てるキーを入力してください\n例: Ctrl+K、Alt+F、F4',
                style: TextStyle(color: Colors.white54, fontSize: 12)),
            const SizedBox(height: 12),
            TextField(
              controller: ctrl,
              autofocus: true,
              style: const TextStyle(color: Colors.white, fontSize: 14,
                  fontWeight: FontWeight.w700, letterSpacing: 1),
              textAlign: TextAlign.center,
              onChanged: (_) {
                // 入力が変わったらエラーメッセージをクリア
                if (conflictMsg != null) setEd(() => conflictMsg = null);
              },
              decoration: InputDecoration(
                filled: true,
                fillColor: conflictMsg != null
                    ? Colors.redAccent.withValues(alpha: 0.10)
                    : Colors.white.withValues(alpha: 0.07),
                hintText: defaultKey,
                hintStyle: const TextStyle(color: Colors.white24, fontSize: 13),
                border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: BorderSide.none),
                enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: BorderSide(
                      color: conflictMsg != null
                          ? Colors.redAccent.withValues(alpha: 0.7)
                          : Colors.transparent,
                    )),
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
              ),
              onSubmitted: (_) => tryToSave(),
            ),
            // 重複エラーメッセージ
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 180),
              child: conflictMsg != null
                  ? Padding(
                      key: const ValueKey('conflict'),
                      padding: const EdgeInsets.only(top: 8),
                      child: Row(children: [
                        const Icon(Icons.error_outline_rounded,
                            color: Colors.redAccent, size: 14),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '割り当てられません（「$conflictMsg」に使用中）',
                            style: const TextStyle(
                                color: Colors.redAccent, fontSize: 11),
                          ),
                        ),
                      ]),
                    )
                  : const SizedBox(key: ValueKey('empty'), height: 4),
            ),
            const SizedBox(height: 4),
            Text('デフォルト: $defaultKey',
                style: const TextStyle(color: Colors.white24, fontSize: 10)),
          ]),
          actions: [
            TextButton(
              onPressed: () {
                onSave('');
                Navigator.pop(dctx);
              },
              child: const Text('デフォルトに戻す',
                  style: TextStyle(color: Colors.white38, fontSize: 12)),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dctx),
              child: const Text('キャンセル',
                  style: TextStyle(color: Colors.white54)),
            ),
            ElevatedButton(
              onPressed: tryToSave,
              style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF6C63FF)),
              child: const Text('保存'),
            ),
          ],
        );
      }),
    );
  }
}

// ─── インラインタイトル編集ダイアログ ─────────────────────────────────────────

class _InlineTitleDialog extends StatefulWidget {
  final MindMapNode node;
  final TextEditingController titleController;
  final TextEditingController memoController;
  final void Function(String title, String memo) onSave;
  const _InlineTitleDialog({
    required this.node,
    required this.titleController,
    required this.memoController,
    required this.onSave,
  });
  @override
  State<_InlineTitleDialog> createState() => _InlineTitleDialogState();
}

class _InlineTitleDialogState extends State<_InlineTitleDialog> {
  final FocusNode _escFocus = FocusNode();
  final FocusNode _titleFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    // Focus ウィジェットより先に、タイトル TextField に確実にフォーカスを渡す
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _titleFocus.requestFocus();
    });
  }

  @override
  void dispose() {
    _escFocus.dispose();
    _titleFocus.dispose();
    super.dispose();
  }

  void _submit() {
    widget.onSave(
      widget.titleController.text.trim(),
      widget.memoController.text.trim(),
    );
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      autofocus: true,
      focusNode: _escFocus,
      onKeyEvent: (node, event) {
        if (event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.escape) {
          // Escでも保存して閉じる（途中まで変更したものを破棄しない）
          _submit();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: GestureDetector(
        onTap: _submit,
        child: Scaffold(
          backgroundColor: Colors.black.withValues(alpha: 0.5),
          body: Center(
            child: GestureDetector(
              onTap: () {}, // ダイアログ内タップで閉じない
              child: Container(
                width: 280,
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                decoration: BoxDecoration(
                  color: const Color(0xFF1E1E2E),
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(
                      color: widget.node.color.withValues(alpha: 0.7), width: 2),
                  boxShadow: [
                    BoxShadow(
                        color: widget.node.color.withValues(alpha: 0.3),
                        blurRadius: 24,
                        spreadRadius: 2),
                    BoxShadow(
                        color: Colors.black.withValues(alpha: 0.5),
                        blurRadius: 16),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(children: [
                      Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                            color: widget.node.color, shape: BoxShape.circle),
                      ),
                      const SizedBox(width: 8),
                      const Text('ノードを編集',
                          style: TextStyle(
                              color: Colors.white54,
                              fontSize: 11,
                              fontWeight: FontWeight.w500)),
                    ]),
                    const SizedBox(height: 10),
                    // タイトル
                    TextField(
                      controller: widget.titleController,
                      focusNode: _titleFocus,
                      autofocus: false,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.w700),
                      decoration: InputDecoration(
                        filled: true,
                        fillColor: Colors.white.withValues(alpha: 0.06),
                        hintText: 'タイトル',
                        hintStyle: const TextStyle(
                            color: Colors.white30, fontSize: 14),
                        border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide.none),
                        contentPadding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 10),
                      ),
                      onSubmitted: (_) => _submit(),
                    ),
                    const SizedBox(height: 8),
                    // メモ
                    TextField(
                      controller: widget.memoController,
                      maxLines: 4,
                      minLines: 2,
                      style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 13),
                      decoration: InputDecoration(
                        filled: true,
                        fillColor: Colors.white.withValues(alpha: 0.04),
                        hintText: 'メモ（任意）',
                        hintStyle: const TextStyle(
                            color: Colors.white24, fontSize: 12),
                        border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide.none),
                        contentPadding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 10),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(children: [
                      Expanded(
                        child: GestureDetector(
                          onTap: () => Navigator.of(context).pop(),
                          child: Container(
                            padding: const EdgeInsets.symmetric(vertical: 9),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.07),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: const Center(
                              child: Text('キャンセル',
                                  style: TextStyle(
                                      color: Colors.white54, fontSize: 13)),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: GestureDetector(
                          onTap: _submit,
                          child: Container(
                            padding: const EdgeInsets.symmetric(vertical: 9),
                            decoration: BoxDecoration(
                              color: widget.node.color,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: const Center(
                              child: Text('保存',
                                  style: TextStyle(
                                      color: Colors.white,
                                      fontSize: 13,
                                      fontWeight: FontWeight.w700)),
                            ),
                          ),
                        ),
                      ),
                    ]),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ─── 接続削除オーバーレイ ──────────────────────────────────────────────────────

class _ConnectionActionOverlay extends StatefulWidget {
  final Offset screenPos;
  final NodeConnection connection;
  final int selectedCount;
  final VoidCallback onClose;
  final VoidCallback onDelete;
  final VoidCallback onReverse;
  final ValueChanged<double> onStrokeWidthChanged;
  final ValueChanged<bool> onShowArrowChanged;
  final ValueChanged<double> onArrowHeadScaleChanged;
  const _ConnectionActionOverlay({
    required this.screenPos,
    required this.connection,
    this.selectedCount = 1,
    required this.onClose,
    required this.onDelete,
    required this.onReverse,
    required this.onStrokeWidthChanged,
    required this.onShowArrowChanged,
    required this.onArrowHeadScaleChanged,
  });
  @override
  State<_ConnectionActionOverlay> createState() =>
      _ConnectionActionOverlayState();
}

class _ConnectionActionOverlayState extends State<_ConnectionActionOverlay>
    with SingleTickerProviderStateMixin {
  late AnimationController _anim;
  late Animation<double> _scale;
  late double _sw;
  late bool _arrow;
  late double _arrowScale;

  @override
  void initState() {
    super.initState();
    _sw = widget.connection.strokeWidth;
    _arrow = widget.connection.showArrow;
    _arrowScale = widget.connection.arrowHeadScale;
    _anim = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 160));
    _scale = CurvedAnimation(parent: _anim, curve: Curves.easeOutBack);
    _anim.forward();
  }

  @override
  void dispose() {
    _anim.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const double barW = 220.0;
    final mq = MediaQuery.of(context);
    double left = widget.screenPos.dx - barW / 2;
    double top = widget.screenPos.dy - 160;
    left = left.clamp(8.0, mq.size.width - barW - 8.0);
    top = top.clamp(mq.padding.top + 64.0, mq.size.height - 220.0);

    return Stack(children: [
      Positioned.fill(
        child: GestureDetector(
          onTap: widget.onClose,
          behavior: HitTestBehavior.translucent,
          child: const SizedBox.expand(),
        ),
      ),
      Positioned(
        left: left,
        top: top,
        child: ScaleTransition(
          scale: _scale,
          alignment: Alignment.bottomCenter,
          child: Material(
            color: Colors.transparent,
            child: Container(
              width: barW,
              padding:
                  const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: const Color(0xFF1A1A30),
                borderRadius: BorderRadius.circular(20),
                border:
                    Border.all(color: Colors.white.withValues(alpha: 0.15)),
                boxShadow: [
                  BoxShadow(
                      color: Colors.black.withValues(alpha: 0.6),
                      blurRadius: 24,
                      offset: const Offset(0, 8))
                ],
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(widget.selectedCount > 1
                      ? '接続の設定（${widget.selectedCount}本）'
                      : '接続の設定',
                      style: TextStyle(
                          color: Colors.white54,
                          fontSize: 11,
                          fontWeight: FontWeight.w600)),
                  const SizedBox(height: 10),
                  // ── 線の太さ ──
                  Row(children: [
                    const Icon(Icons.line_weight_rounded,
                        color: Colors.white38, size: 14),
                    const SizedBox(width: 4),
                    const Text('太さ',
                        style: TextStyle(color: Colors.white38, fontSize: 10)),
                    Expanded(
                      child: SliderTheme(
                        data: SliderThemeData(
                          trackHeight: 2,
                          thumbShape: const RoundSliderThumbShape(
                              enabledThumbRadius: 5),
                          activeTrackColor: const Color(0xFF4FC3F7),
                          inactiveTrackColor:
                              Colors.white.withValues(alpha: 0.1),
                          thumbColor: Colors.white,
                          overlayShape: const RoundSliderOverlayShape(
                              overlayRadius: 10),
                        ),
                        child: Slider(
                          value: _sw,
                          min: 1.0,
                          max: 8.0,
                          divisions: 7,
                          onChanged: (v) {
                            setState(() => _sw = v);
                            widget.onStrokeWidthChanged(v);
                          },
                        ),
                      ),
                    ),
                    Text('${_sw.round()}',
                        style: const TextStyle(
                            color: Color(0xFF4FC3F7), fontSize: 10)),
                  ]),
                  // ── 矢印先端のサイズ ──
                  Row(children: [
                    const Icon(Icons.arrow_forward_rounded,
                        color: Colors.white38, size: 14),
                    const SizedBox(width: 4),
                    const Text('矢印',
                        style: TextStyle(color: Colors.white38, fontSize: 10)),
                    Expanded(
                      child: SliderTheme(
                        data: SliderThemeData(
                          trackHeight: 2,
                          thumbShape: const RoundSliderThumbShape(
                              enabledThumbRadius: 5),
                          activeTrackColor: const Color(0xFFBA68C8),
                          inactiveTrackColor:
                              Colors.white.withValues(alpha: 0.1),
                          thumbColor: Colors.white,
                          overlayShape: const RoundSliderOverlayShape(
                              overlayRadius: 10),
                        ),
                        child: Slider(
                          value: _arrowScale.clamp(0.5, 3.0),
                          min: 0.5,
                          max: 3.0,
                          divisions: 25,
                          onChanged: _arrow
                              ? (v) {
                                  setState(() => _arrowScale = v);
                                  widget.onArrowHeadScaleChanged(v);
                                }
                              : null,
                        ),
                      ),
                    ),
                    Text('${(_arrowScale * 200).round()}%',
                        style: TextStyle(
                            color: _arrow
                                ? const Color(0xFFBA68C8)
                                : Colors.white24,
                            fontSize: 10)),
                  ]),
                  // ── 矢印 ON/OFF ──
                  GestureDetector(
                    onTap: () {
                      setState(() => _arrow = !_arrow);
                      widget.onShowArrowChanged(_arrow);
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 7),
                      decoration: BoxDecoration(
                        color: _arrow
                            ? const Color(0xFF43B97F).withValues(alpha: 0.15)
                            : Colors.white.withValues(alpha: 0.05),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: _arrow
                              ? const Color(0xFF43B97F).withValues(alpha: 0.4)
                              : Colors.white.withValues(alpha: 0.1),
                        ),
                      ),
                      child: Row(children: [
                        Icon(
                          _arrow
                              ? Icons.arrow_forward_rounded
                              : Icons.remove_rounded,
                          color: _arrow
                              ? const Color(0xFF43B97F)
                              : Colors.white38,
                          size: 16,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          _arrow ? '矢印あり' : '矢印なし',
                          style: TextStyle(
                            color: _arrow
                                ? const Color(0xFF43B97F)
                                : Colors.white54,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const Spacer(),
                        Icon(
                          _arrow
                              ? Icons.check_circle_rounded
                              : Icons.circle_outlined,
                          color: _arrow
                              ? const Color(0xFF43B97F)
                              : Colors.white24,
                          size: 16,
                        ),
                      ]),
                    ),
                  ),
                  const SizedBox(height: 10),
                  // ── 方向を反転 ──
                  Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                    _Btn(
                      icon: Icons.swap_horiz_rounded,
                      label: '方向反転',
                      color: const Color(0xFF4FC3F7),
                      size: 40.0,
                      onTap: widget.onReverse,
                    ),
                    const SizedBox(width: 8),
                    // ── 削除ボタン ──
                    _Btn(
                      icon: Icons.link_off_rounded,
                      label: '削除',
                      color: Colors.red.shade400,
                      size: 40.0,
                      onTap: widget.onDelete,
                    ),
                  ]),
                ],
              ),
            ),
          ),
        ),
      ),
    ]);
  }
}

// ─── Overlay: 上にボタン、下にカラー＋サイズ ─────────────────────────────────

class _ActionOverlay extends StatefulWidget {
  final Offset screenTopPos;
  final Offset screenBottomPos;
  final VoidCallback onClose, onEdit, onMemo, onLink, onDelete, onCollapse, onSearch, onCycleAnchor, onAttach, onAI;
  final void Function(Color) onColor;
  final void Function(double w, double h) onSizeChanged;
  /// ノード個別フォントサイズ変更（null = デフォルトにリセット）
  final void Function(double? size) onTitleFontSizeChanged;
  final void Function(double? size) onMemoFontSizeChanged;
  final Color nodeColor;
  final double nodeWidth, nodeHeight;
  /// 現在のノード個別設定値（null = デフォルト使用中）
  final double? nodeTitleFontSize;
  final double? nodeMemoFontSize;
  /// グローバルデフォルト（スライダーの初期値に使用）
  final double defaultTitleFontSize;
  final double defaultMemoFontSize;
  final NodeAnchorMode anchorMode;
  final bool hasChildren, isCollapsed;
  const _ActionOverlay({
    required this.screenTopPos, required this.screenBottomPos,
    required this.onClose, required this.onEdit, required this.onMemo,
    required this.onLink, required this.onDelete, required this.onColor,
    required this.onCollapse, required this.onSizeChanged, required this.onSearch,
    required this.onCycleAnchor, required this.onAttach, required this.onAI, required this.anchorMode,
    required this.nodeColor, required this.nodeWidth, required this.nodeHeight,
    required this.hasChildren, required this.isCollapsed,
    required this.onTitleFontSizeChanged, required this.onMemoFontSizeChanged,
    required this.defaultTitleFontSize, required this.defaultMemoFontSize,
    this.nodeTitleFontSize, this.nodeMemoFontSize,
  });
  @override
  State<_ActionOverlay> createState() => _ActionOverlayState();
}

class _ActionOverlayState extends State<_ActionOverlay>
    with SingleTickerProviderStateMixin {
  late AnimationController _anim;
  late Animation<double> _scale;
  late double _w, _h;
  late double _titleFs, _memoFs;

  static const _colors = [
    Color(0xFF6C63FF), Color(0xFF43B97F), Color(0xFFFF6B6B),
    Color(0xFFFFB347), Color(0xFF4FC3F7), Color(0xFFBA68C8),
    Color(0xFFE53935), Color(0xFF00897B),
  ];

  @override
  void initState() {
    super.initState();
    _w = widget.nodeWidth; _h = widget.nodeHeight;
    _titleFs = widget.nodeTitleFontSize ?? widget.defaultTitleFontSize;
    _memoFs  = widget.nodeMemoFontSize  ?? widget.defaultMemoFontSize;
    _anim = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 180));
    _scale = CurvedAnimation(parent: _anim, curve: Curves.easeOutBack);
    _anim.forward();
  }

  @override
  void dispose() { _anim.dispose(); super.dispose(); }

  IconData _anchorModeIcon(NodeAnchorMode mode) {
    switch (mode) {
      case NodeAnchorMode.twoWay: return Icons.swap_horiz_rounded;
      case NodeAnchorMode.fourWay: return Icons.control_camera_rounded;
      case NodeAnchorMode.eightWay: return Icons.apps_rounded;
    }
  }

  String _anchorModeLabel(NodeAnchorMode mode) {
    switch (mode) {
      case NodeAnchorMode.twoWay: return '2方向';
      case NodeAnchorMode.fourWay: return '4方向';
      case NodeAnchorMode.eightWay: return '8方向';
    }
  }

  BoxDecoration _barDeco() => BoxDecoration(
    color: const Color(0xFF1A1A30),
    borderRadius: BorderRadius.circular(20),
    border: Border.all(color: Colors.white.withValues(alpha: 0.15)),
    boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.6),
        blurRadius: 24, offset: const Offset(0, 8))],
  );

  @override
  Widget build(BuildContext context) {
    const double btnSize = 36.0, btnGap = 4.0;
    final int count = widget.hasChildren ? 10 : 9;
    final double topBarW = btnSize * count + btnGap * (count - 1) + 24;
    const double bottomBarW = 240.0;
    final mq = MediaQuery.of(context);
    final screenW = mq.size.width;
    final screenH = mq.size.height;

    // 上バーの幅を画面幅に収める
    final double clampedTopBarW = topBarW.clamp(0.0, screenW - 16);
    double tL = (widget.screenTopPos.dx - clampedTopBarW / 2).clamp(8.0, (screenW - clampedTopBarW - 8).clamp(8.0, screenW));
    double tT = (widget.screenTopPos.dy - btnSize - 56).clamp(mq.padding.top + 8, screenH - 100);
    double bL = (widget.screenBottomPos.dx - bottomBarW / 2).clamp(8.0, (screenW - bottomBarW - 8).clamp(8.0, screenW));
    double bT = (widget.screenBottomPos.dy + 12).clamp(mq.padding.top + 8, screenH - 180);

    final topBarContent = Row(mainAxisSize: MainAxisSize.min, children: [
      _Btn(icon: Icons.edit_rounded, label: '編集', color: const Color(0xFF4FC3F7), size: btnSize, onTap: widget.onEdit),
      const SizedBox(width: btnGap),
      _Btn(icon: Icons.auto_awesome_rounded, label: 'AI', color: const Color(0xFFBA68C8), size: btnSize, onTap: widget.onAI),
      const SizedBox(width: btnGap),
      _Btn(icon: Icons.link_rounded, label: 'リンク', color: const Color(0xFFFFB347), size: btnSize, onTap: widget.onLink),
      const SizedBox(width: btnGap),
      _Btn(icon: Icons.attach_file_rounded, label: '添付', color: const Color(0xFFFF6B6B), size: btnSize, onTap: widget.onAttach),
      const SizedBox(width: btnGap),
      _Btn(icon: Icons.search_rounded, label: '検索', color: const Color(0xFF90CAF9), size: btnSize, onTap: widget.onSearch),
      const SizedBox(width: btnGap),
      _Btn(icon: _anchorModeIcon(widget.anchorMode),
          label: _anchorModeLabel(widget.anchorMode),
          color: const Color(0xFF78909C), size: btnSize, onTap: widget.onCycleAnchor),
      if (widget.hasChildren) ...[
        const SizedBox(width: btnGap),
        _Btn(icon: widget.isCollapsed ? Icons.unfold_more_rounded : Icons.unfold_less_rounded,
            label: widget.isCollapsed ? '展開' : '格納', color: const Color(0xFF7E57C2), size: btnSize, onTap: widget.onCollapse),
      ],
      const SizedBox(width: btnGap),
      _Btn(icon: Icons.delete_rounded, label: '削除', color: Colors.red.shade400, size: btnSize, onTap: widget.onDelete),
    ]);

    return Stack(children: [
      Positioned.fill(child: GestureDetector(onTap: widget.onClose,
          behavior: HitTestBehavior.translucent, child: const SizedBox.expand())),
      // ── 上: ボタン ──
      Positioned(left: tL, top: tT, child: ScaleTransition(
        scale: _scale, alignment: Alignment.bottomCenter,
        child: Material(color: Colors.transparent, child: Container(
          constraints: BoxConstraints(maxWidth: clampedTopBarW),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: _barDeco(),
          child: topBarW > screenW - 16
              ? SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: topBarContent,
                )
              : topBarContent,
        )),
      )),
      // ── 下: カラー＋サイズ＋文字サイズ ──
      Positioned(left: bL, top: bT, child: ScaleTransition(
        scale: _scale, alignment: Alignment.topCenter,
        child: Material(color: Colors.transparent, child: Container(
          width: bottomBarW,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: _barDeco(),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            // カラー
            Row(mainAxisAlignment: MainAxisAlignment.center, children: _colors.map((c) {
              final on = c.value == widget.nodeColor.value;
              return GestureDetector(onTap: () => widget.onColor(c), child: Container(
                width: 22, height: 22,
                margin: const EdgeInsets.symmetric(horizontal: 1.5),
                decoration: BoxDecoration(color: c, shape: BoxShape.circle,
                  border: on ? Border.all(color: Colors.white, width: 2.5)
                      : Border.all(color: Colors.white.withValues(alpha: 0.2), width: 1),
                  boxShadow: on ? [BoxShadow(color: c.withValues(alpha: 0.5), blurRadius: 6, spreadRadius: 1)] : null),
              ));
            }).toList()),
            const SizedBox(height: 6),
            // ノードサイズ
            _sizeRow(Icons.swap_horiz_rounded, '横幅', _w, 80, 300, const Color(0xFF4FC3F7), (v) {
              setState(() => _w = v); widget.onSizeChanged(_w, _h);
            }),
            _sizeRow(Icons.height_rounded, '縦幅', _h, 36, 200, const Color(0xFF43B97F), (v) {
              setState(() => _h = v); widget.onSizeChanged(_w, _h);
            }),
            const Divider(color: Colors.white10, height: 10),
            // 文字サイズ
            Row(children: [
              const Icon(Icons.title_rounded, color: Colors.white38, size: 13),
              const SizedBox(width: 2),
              const Text('タイトル', style: TextStyle(color: Colors.white38, fontSize: 10)),
              Expanded(child: SliderTheme(
                data: SliderThemeData(
                  trackHeight: 2, thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
                  activeTrackColor: const Color(0xFF4FC3F7),
                  inactiveTrackColor: Colors.white.withValues(alpha: 0.1),
                  thumbColor: Colors.white,
                  overlayShape: const RoundSliderOverlayShape(overlayRadius: 10)),
                child: Slider(value: _titleFs, min: 8, max: 28, onChanged: (v) {
                  setState(() { _titleFs = v; });
                  widget.onTitleFontSizeChanged(v);
                }),
              )),
              Text('${_titleFs.round()}', style: const TextStyle(
                  color: Color(0xFF4FC3F7), fontSize: 10)),
            ]),
            Row(children: [
              const Icon(Icons.notes_rounded, color: Colors.white38, size: 13),
              const SizedBox(width: 2),
              const Text('メモ字', style: TextStyle(color: Colors.white38, fontSize: 10)),
              Expanded(child: SliderTheme(
                data: SliderThemeData(
                  trackHeight: 2, thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
                  activeTrackColor: const Color(0xFF43B97F),
                  inactiveTrackColor: Colors.white.withValues(alpha: 0.1),
                  thumbColor: Colors.white,
                  overlayShape: const RoundSliderOverlayShape(overlayRadius: 10)),
                child: Slider(value: _memoFs, min: 6, max: 22, onChanged: (v) {
                  setState(() { _memoFs = v; });
                  widget.onMemoFontSizeChanged(v);
                }),
              )),
              Text('${_memoFs.round()}', style: const TextStyle(
                  color: Color(0xFF43B97F), fontSize: 10)),
            ]),
          ]),
        )),
      )),
    ]);
  }

  Widget _sizeRow(IconData icon, String label, double val, double min, double max, Color color, ValueChanged<double> onChanged) {
    return Row(children: [
      Icon(icon, color: Colors.white38, size: 14),
      const SizedBox(width: 2),
      Text(label, style: const TextStyle(color: Colors.white38, fontSize: 10)),
      Expanded(child: SliderTheme(
        data: SliderThemeData(
          trackHeight: 2, thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
          activeTrackColor: color, inactiveTrackColor: Colors.white.withValues(alpha: 0.1),
          thumbColor: Colors.white, overlayShape: const RoundSliderOverlayShape(overlayRadius: 10)),
        child: Slider(value: val, min: min, max: max, onChanged: onChanged),
      )),
      Text('${val.round()}', style: const TextStyle(color: Colors.white38, fontSize: 10)),
    ]);
  }
}

class _AiOptionTile extends StatelessWidget {
  final IconData icon;
  final String label, subtitle;
  final Color color;
  final VoidCallback onTap;
  const _AiOptionTile({
    required this.icon, required this.label, required this.subtitle,
    required this.color, required this.onTap,
  });
  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: color.withValues(alpha: 0.3)),
        ),
        child: Row(children: [
          Icon(icon, color: color, size: 22),
          const SizedBox(width: 12),
          Expanded(child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: TextStyle(color: color, fontSize: 13, fontWeight: FontWeight.w700)),
              const SizedBox(height: 2),
              Text(subtitle, style: const TextStyle(color: Colors.white38, fontSize: 10)),
            ],
          )),
          Icon(Icons.chevron_right_rounded, color: color.withValues(alpha: 0.5), size: 18),
        ]),
      ),
    );
  }
}

class _AiCountSelector extends StatefulWidget {
  final int value;
  final int min;
  final int max;
  final ValueChanged<int> onChanged;
  const _AiCountSelector({
    required this.value, required this.min, required this.max,
    required this.onChanged,
  });
  @override
  State<_AiCountSelector> createState() => _AiCountSelectorState();
}

class _AiCountSelectorState extends State<_AiCountSelector> {
  late TextEditingController _ctrl;
  bool _editing = false;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: '${widget.value}');
  }

  @override
  void didUpdateWidget(covariant _AiCountSelector old) {
    super.didUpdateWidget(old);
    if (!_editing && widget.value != old.value) {
      _ctrl.text = '${widget.value}';
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _applyInput() {
    final parsed = int.tryParse(_ctrl.text.trim());
    int v = parsed ?? widget.value;
    if (v < widget.min) v = widget.min;
    if (v > widget.max) v = widget.max;
    _ctrl.text = '$v';
    _editing = false;
    if (v != widget.value) widget.onChanged(v);
  }

  @override
  Widget build(BuildContext context) {
    return Row(mainAxisSize: MainAxisSize.min, children: [
      GestureDetector(
        onTap: widget.value > widget.min
            ? () => widget.onChanged(widget.value - 1)
            : null,
        child: Container(
          width: 28, height: 28,
          decoration: BoxDecoration(
            color: widget.value > widget.min
                ? Colors.white.withValues(alpha: 0.1)
                : Colors.white.withValues(alpha: 0.03),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Icon(Icons.remove, size: 16,
              color: widget.value > widget.min
                  ? Colors.white70
                  : Colors.white24),
        ),
      ),
      SizedBox(
        width: 44,
        height: 28,
        child: TextField(
          controller: _ctrl,
          keyboardType: TextInputType.number,
          textAlign: TextAlign.center,
          style: const TextStyle(
              color: Colors.white,
              fontSize: 14,
              fontWeight: FontWeight.bold),
          decoration: InputDecoration(
            isDense: true,
            contentPadding: const EdgeInsets.symmetric(vertical: 4),
            filled: true,
            fillColor: Colors.white.withValues(alpha: 0.05),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(6),
              borderSide: BorderSide.none,
            ),
          ),
          onTap: () => _editing = true,
          onChanged: (_) => _editing = true,
          onEditingComplete: _applyInput,
          onSubmitted: (_) => _applyInput(),
          onTapOutside: (_) {
            if (_editing) _applyInput();
          },
        ),
      ),
      GestureDetector(
        onTap: widget.value < widget.max
            ? () => widget.onChanged(widget.value + 1)
            : null,
        child: Container(
          width: 28, height: 28,
          decoration: BoxDecoration(
            color: widget.value < widget.max
                ? Colors.white.withValues(alpha: 0.1)
                : Colors.white.withValues(alpha: 0.03),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Icon(Icons.add, size: 16,
              color: widget.value < widget.max
                  ? Colors.white70
                  : Colors.white24),
        ),
      ),
    ]);
  }
}

class _GroupMenuBtn extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;
  const _GroupMenuBtn({
    required this.icon, required this.label,
    required this.color, required this.onTap,
  });
  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: color.withValues(alpha: 0.25)),
        ),
        child: Row(children: [
          Icon(icon, color: color, size: 18),
          const SizedBox(width: 10),
          Expanded(child: Text(label,
              style: TextStyle(color: color, fontSize: 12,
                  fontWeight: FontWeight.w600))),
          Icon(Icons.chevron_right_rounded,
              color: color.withValues(alpha: 0.4), size: 16),
        ]),
      ),
    );
  }
}

class _Btn extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color color;
  final double size;
  final VoidCallback onTap;
  const _Btn(
      {required this.icon,
      required this.label,
      required this.color,
      required this.size,
      required this.onTap});
  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            color: color,
            shape: BoxShape.circle,
            border: Border.all(color: Colors.white, width: 2),
            boxShadow: [
              BoxShadow(
                  color: color.withValues(alpha: 0.55),
                  blurRadius: 8,
                  offset: const Offset(0, 3))
            ],
          ),
          child: Icon(icon, color: Colors.white, size: size * 0.44),
        ),
        const SizedBox(height: 4),
        Text(label,
            style: const TextStyle(
                color: Colors.white70,
                fontSize: 9,
                fontWeight: FontWeight.w600)),
      ]),
    );
  }
}

// ─── 下部ツールバー用ボタン ──────────────────────────────────────────────────

class _ToolBarBtn extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;
  const _ToolBarBtn({
    required this.icon,
    required this.label,
    required this.color,
    required this.onTap,
  });
  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(10),
              boxShadow: [
                BoxShadow(
                  color: color.withValues(alpha: 0.3),
                  blurRadius: 6,
                  offset: const Offset(0, 2),
                ),
              ],
            ),
            child: Icon(icon, color: Colors.white, size: 17),
          ),
          const SizedBox(height: 2),
          Text(label,
              style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.5),
                  fontSize: 8,
                  fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }
}

// ─── PC版右クリックメニュー アイテム ─────────────────────────────────────────

class _CtxMenuItem extends StatefulWidget {
  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;
  const _CtxMenuItem({
    required this.icon,
    required this.label,
    required this.color,
    required this.onTap,
  });
  @override
  State<_CtxMenuItem> createState() => _CtxMenuItemState();
}

class _CtxMenuItemState extends State<_CtxMenuItem> {
  bool _hovered = false;
  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 80),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: _hovered
                ? widget.color.withValues(alpha: 0.15)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(children: [
            Container(
              width: 26,
              height: 26,
              decoration: BoxDecoration(
                color: widget.color.withValues(alpha: 0.2),
                shape: BoxShape.circle,
              ),
              child: Icon(widget.icon, color: widget.color, size: 14),
            ),
            const SizedBox(width: 10),
            Text(widget.label,
                style: const TextStyle(color: Colors.white, fontSize: 13)),
          ]),
        ),
      ),
    );
  }
}

// ─── PC版右クリックメニュー トグル項目（チェックマーク付き） ───────────────

class _CtxMenuToggle extends StatefulWidget {
  final IconData icon;
  final String label;
  final Color color;
  final bool checked;
  final VoidCallback onTap;
  const _CtxMenuToggle({
    required this.icon,
    required this.label,
    required this.color,
    required this.checked,
    required this.onTap,
  });
  @override
  State<_CtxMenuToggle> createState() => _CtxMenuToggleState();
}

class _CtxMenuToggleState extends State<_CtxMenuToggle> {
  bool _hovered = false;
  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 80),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          decoration: BoxDecoration(
            color: _hovered
                ? widget.color.withValues(alpha: 0.15)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(children: [
            Container(
              width: 26,
              height: 26,
              decoration: BoxDecoration(
                color: widget.checked
                    ? widget.color.withValues(alpha: 0.25)
                    : Colors.white.withValues(alpha: 0.06),
                shape: BoxShape.circle,
              ),
              child: Icon(widget.icon,
                  color: widget.checked ? widget.color : Colors.white38,
                  size: 14),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(widget.label,
                  style: TextStyle(
                      color: widget.checked ? Colors.white : Colors.white60,
                      fontSize: 13)),
            ),
            if (widget.checked)
              Icon(Icons.check_rounded, color: widget.color, size: 16),
          ]),
        ),
      ),
    );
  }
}

// ─── PC版右クリックメニュー：ノード個別文字サイズリアルタイム調整 ──────────────

class _CtxFontSizeRow extends StatefulWidget {
  final String nodeId;
  final MindMapNode node;
  final MindMapProvider provider;
  final double defaultTitleFontSize;
  final double defaultMemoFontSize;
  const _CtxFontSizeRow({
    required this.nodeId,
    required this.node,
    required this.provider,
    required this.defaultTitleFontSize,
    required this.defaultMemoFontSize,
  });
  @override
  State<_CtxFontSizeRow> createState() => _CtxFontSizeRowState();
}

class _CtxFontSizeRowState extends State<_CtxFontSizeRow> {
  late double _titleFs;
  late double _memoFs;

  @override
  void initState() {
    super.initState();
    _titleFs = widget.node.titleFontSize ?? widget.defaultTitleFontSize;
    _memoFs = widget.node.memoFontSize ?? widget.defaultMemoFontSize;
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('文字サイズ',
              style: TextStyle(color: Colors.white38, fontSize: 10,
                  fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          // タイトル
          Row(children: [
            const Icon(Icons.title_rounded, color: Colors.white38, size: 13),
            const SizedBox(width: 3),
            const Text('T', style: TextStyle(color: Colors.white38, fontSize: 10)),
            Expanded(
              child: SliderTheme(
                data: SliderThemeData(
                  trackHeight: 2,
                  thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
                  activeTrackColor: const Color(0xFFFFB347),
                  inactiveTrackColor: Colors.white.withValues(alpha: 0.1),
                  thumbColor: Colors.white,
                  overlayShape: const RoundSliderOverlayShape(overlayRadius: 10),
                ),
                child: Slider(
                  value: _titleFs.clamp(8.0, 28.0),
                  min: 8,
                  max: 28,
                  onChanged: (v) {
                    setState(() => _titleFs = v);
                    // リアルタイムでノードに反映
                    widget.provider.updateNodeTitleFontSize(widget.nodeId, v);
                  },
                ),
              ),
            ),
            SizedBox(
              width: 24,
              child: Text('${_titleFs.round()}',
                  style: const TextStyle(
                      color: Color(0xFFFFB347), fontSize: 10,
                      fontWeight: FontWeight.bold)),
            ),
          ]),
          // メモ
          Row(children: [
            const Icon(Icons.notes_rounded, color: Colors.white38, size: 13),
            const SizedBox(width: 3),
            const Text('M', style: TextStyle(color: Colors.white38, fontSize: 10)),
            Expanded(
              child: SliderTheme(
                data: SliderThemeData(
                  trackHeight: 2,
                  thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
                  activeTrackColor: const Color(0xFF43B97F),
                  inactiveTrackColor: Colors.white.withValues(alpha: 0.1),
                  thumbColor: Colors.white,
                  overlayShape: const RoundSliderOverlayShape(overlayRadius: 10),
                ),
                child: Slider(
                  value: _memoFs.clamp(6.0, 22.0),
                  min: 6,
                  max: 22,
                  onChanged: (v) {
                    setState(() => _memoFs = v);
                    widget.provider.updateNodeMemoFontSize(widget.nodeId, v);
                  },
                ),
              ),
            ),
            SizedBox(
              width: 24,
              child: Text('${_memoFs.round()}',
                  style: const TextStyle(
                      color: Color(0xFF43B97F), fontSize: 10,
                      fontWeight: FontWeight.bold)),
            ),
          ]),
        ],
      ),
    );
  }
}

// ─── Windows専用 WebView シート（webview_windows使用） ──────────────────────

class _WindowsWebViewSheet extends StatefulWidget {
  final String url;
  final List<String> playlist;
  final int startIndex;
  const _WindowsWebViewSheet({
    required this.url,
    this.playlist = const [],
    this.startIndex = 0,
  });
  @override
  State<_WindowsWebViewSheet> createState() => _WindowsWebViewSheetState();
}

class _WindowsWebViewSheetState extends State<_WindowsWebViewSheet> {
  final wv_win.WebviewController _controller = wv_win.WebviewController();
  bool _initialized = false;
  bool _loading = true;
  String _currentTitle = '';
  double _playbackRate = 1.0;
  bool _isYoutube = false;
  bool _isMp4 = false;
  int _playlistIndex = 0;
  late List<String> _playlist;

  @override
  void initState() {
    super.initState();
    _playlist = widget.playlist.isNotEmpty ? widget.playlist : [widget.url];
    _playlistIndex = widget.startIndex.clamp(0, _playlist.length - 1);
    _initController();
  }

  /// PC版WebViewで再生できるURLに変換する
  /// watch?v= 形式はそのまま（embed不要、WebView2は通常URLで動作）
  /// ローカルmp4 / リモートmp4 → インラインHTMLプレーヤー
  String _toPlayableUrl(String url) {
    final videoId = _extractVideoIdFromWin(url);
    if (videoId != null) {
      // embedを使わず通常のwatch URLをそのまま使用（エラー153回避）
      return 'https://www.youtube.com/watch?v=$videoId';
    }
    // mp4/動画ファイルの場合はHTMLプレーヤーを生成
    if (_isMp4UrlWin(url)) {
      return _buildMp4HtmlPlayer(url);
    }
    return url;
  }

  /// mp4をHTMLビデオプレーヤーでラップ（ローカルパス・リモートURL両対応）
  String _buildMp4HtmlPlayer(String url) {
    // ローカルファイルパスをfile://スキームに変換
    // Windowsパス(C:\...) / Linux・Androidパス(/data/...) 両対応
    String src = url;
    if (!url.startsWith('http') && !url.startsWith('data:') &&
        !url.startsWith('file://')) {
      final normalized = url.replaceAll(r'\', '/');
      src = normalized.startsWith('/') ? 'file://$normalized' : 'file:///$normalized';
    }
    final escaped = src.replaceAll('"', '&quot;');
    final html = '''<!DOCTYPE html><html><head><meta charset="utf-8">
<style>*{margin:0;padding:0;background:#000;}html,body{width:100%;height:100%;overflow:hidden;}
video{width:100%;height:100%;object-fit:contain;display:block;}
</style></head><body>
<video controls autoplay playsinline src="$escaped">
  <source src="$escaped" type="video/mp4">
</video></body></html>''';
    return Uri.dataFromString(html,
        mimeType: 'text/html', encoding: const Utf8Codec()).toString();
  }

  bool _isMp4UrlWin(String url) {
    final lower = url.toLowerCase();
    return lower.endsWith('.mp4') ||
        lower.endsWith('.m4v') ||
        lower.endsWith('.mov') ||
        lower.contains('.mp4?') ||
        lower.contains('/mp4/');
  }

  String? _extractVideoIdFromWin(String url) {
    for (final p in [
      RegExp(r'youtu\.be/([a-zA-Z0-9_-]{11})'),
      RegExp(r'youtube\.com/watch\?.*v=([a-zA-Z0-9_-]{11})'),
      RegExp(r'youtube\.com/embed/([a-zA-Z0-9_-]{11})'),
      RegExp(r'youtube\.com/shorts/([a-zA-Z0-9_-]{11})'),
    ]) {
      final m = p.firstMatch(url);
      if (m != null) return m.group(1);
    }
    return null;
  }

  Future<void> _initController() async {
    try {
      await _controller.initialize();
      _controller.title.listen((t) {
        if (mounted && t != null) {
          setState(() => _currentTitle = _cleanTitle(t));
        }
      });
      _controller.loadingState.listen((state) {
        if (mounted) {
          setState(() =>
              _loading = state == wv_win.LoadingState.loading);
          if (state == wv_win.LoadingState.navigationCompleted) {
            _onPageLoaded();
          }
        }
      });
      await _controller.loadUrl(_toPlayableUrl(_playlist[_playlistIndex]));
      if (mounted) setState(() => _initialized = true);
    } catch (e) {
      // 初期化失敗時はエラー表示
      if (mounted) setState(() => _initialized = false);
    }
  }

  void _onPageLoaded() {
    final originalUrl = _playlist[_playlistIndex];
    _isYoutube = originalUrl.contains('youtube.com') || originalUrl.contains('youtu.be');
    _isMp4 = !_isYoutube && _isMp4UrlWin(originalUrl);
    if (_isYoutube) {
      _injectFocusMode();
      _injectPlaybackRate();
      Future.delayed(const Duration(milliseconds: 800), () {
        if (mounted) { _injectFocusMode(); _injectPlaybackRate(); }
      });
      Future.delayed(const Duration(milliseconds: 2000), () {
        if (mounted) { _injectFocusMode(); _injectPlaybackRate(); }
      });
      Future.delayed(const Duration(milliseconds: 4000), () {
        if (mounted) _injectFocusMode();
      });
    } else if (_isMp4) {
      _injectPlaybackRate();
      Future.delayed(const Duration(milliseconds: 500), () {
        if (mounted) _injectPlaybackRate();
      });
      if (mounted) setState(() {});
    }
  }

  static const String _focusModeCSS = '''
    ytd-masthead, #masthead, #header, ytd-mini-guide-renderer,
    ytd-guide-renderer, #guide, tp-yt-app-drawer,
    #secondary, #secondary-inner, #related,
    ytd-watch-next-secondary-results-renderer,
    #comments, ytd-comments-header-renderer,
    ytd-item-section-renderer, ytd-compact-video-renderer,
    #description, #info-contents, #meta, #info, #owner,
    ytd-video-secondary-info-renderer,
    ytd-watch-metadata, #above-the-fold,
    #subscribe-button, ytd-subscribe-button-renderer,
    ytd-menu-renderer, ytd-button-renderer,
    .ytp-ad-text-overlay,
    ytd-ad-slot-renderer, ytd-banner-promo-renderer,
    #masthead-container, ytd-searchbox,
    ytd-topbar-logo-renderer, #voice-search-button,
    yt-icon-button, #buttons, ytd-toggle-button-renderer,
    .ytp-title-text, .ytp-subtitle-panel,
    .ytp-watermark, .ytp-gradient-top,
    .ytp-chapter-hover-container,
    .html5-endscreen, .ytp-endscreen-content,
    .ytp-ce-element,
    footer, ytd-mealbar-promo-renderer,
    ytd-engagement-panel-section-list-renderer,
    #cinematics { display: none !important; }
    html, body { overflow: hidden !important; background: #000 !important; margin: 0 !important; padding: 0 !important; height: 100% !important; width: 100% !important; }
    ytd-app { --ytd-toolbar-height: 0px !important; }
    #page-manager { margin-top: 0 !important; padding-top: 0 !important; }
    #primary { max-width: 100% !important; padding: 0 !important; margin: 0 !important; }
    ytd-watch-flexy { --ytd-watch-flexy-sidebar-width: 0px !important; }
    #player-container-outer { max-width: 100% !important; padding: 0 !important; }
    #player-container, #player-container-inner { width: 100% !important; max-width: 100% !important; height: 100% !important; max-height: 100% !important; }
    ytd-player, #movie_player { width: 100% !important; height: 100% !important; max-width: 100% !important; max-height: 100% !important; }
    .html5-video-container { width: 100% !important; height: 100% !important; }
    .html5-video-container video { width: 100% !important; height: 100% !important; object-fit: contain !important; }
    .ytp-chrome-bottom { opacity: 1 !important; }
    /* 広告スキップボタンは絶対に隠さない */
    .ytp-ad-skip-button, .ytp-ad-skip-button-modern,
    .ytp-skip-ad-button, .ytp-ad-skip-button-container,
    .ytp-ad-skip-button-slot, .ytp-ad-skip-button-text,
    .ytp-ad-player-overlay-skip-or-preview,
    button[class*="skip"], div[class*="skip-button"] {
      display: flex !important;
      visibility: visible !important;
      opacity: 1 !important;
      pointer-events: auto !important;
      z-index: 99999 !important;
    }
  ''';

  void _injectFocusMode() {
    final css = _focusModeCSS.replaceAll('\n', ' ').replaceAll("'", "\\'");
    _controller.executeScript('''
      (function() {
        var id = "__MM_WIN_FOCUS__";
        if (document.getElementById(id)) return;
        var s = document.createElement("style");
        s.id = id;
        s.textContent = '$css';
        (document.head || document.documentElement).appendChild(s);
      })();
    ''');
  }

  void _injectPlaybackRate() {
    _controller.executeScript('''
      (function() {
        window.__MM_RATE__ = $_playbackRate;
        function applyAll() {
          try {
            var vs = document.querySelectorAll('video');
            for (var i = 0; i < vs.length; i++) {
              if (vs[i].playbackRate !== window.__MM_RATE__) {
                vs[i].playbackRate = window.__MM_RATE__;
              }
            }
          } catch(e) {}
        }
        applyAll();
        if (window.__MM_RATE_INSTALLED__) return;
        window.__MM_RATE_INSTALLED__ = true;
        setInterval(applyAll, 200);
        document.addEventListener('ratechange', function(e) {
          try {
            if (e.target && e.target.tagName === 'VIDEO' &&
                e.target.playbackRate !== window.__MM_RATE__) {
              e.target.playbackRate = window.__MM_RATE__;
            }
          } catch(err) {}
        }, true);
        document.addEventListener('loadeddata', applyAll, true);
        document.addEventListener('play', applyAll, true);
      })();
    ''');
  }

  void _changeRate(double rate) {
    setState(() => _playbackRate = rate);
    _injectPlaybackRate();
  }

  /// タイトルから不要なサフィックスを除去
  String _cleanTitle(String raw) {
    if (raw.isEmpty) return '';
    // data:URIの場合はファイル名を表示
    if (raw.startsWith('data:')) {
      final originalUrl = _playlist[_playlistIndex];
      final name = originalUrl.split('/').last.split('\\').last;
      return name.length > 60 ? '${name.substring(0, 57)}...' : name;
    }
    // YouTube系のサフィックスを削除
    var cleaned = raw
        .replaceAll(RegExp(r'\s*[-–—]\s*YouTube\s*$', caseSensitive: false), '')
        .replaceAll(RegExp(r'\s*[-–—]\s*m\.youtube\.com\s*$', caseSensitive: false), '')
        .trim();
    if (cleaned.length > 80) cleaned = '${cleaned.substring(0, 77)}...';
    return cleaned;
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(children: [
      // タイトルバー
      Container(
        color: const Color(0xFF1A1A2E),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(children: [
          Container(
            width: 24, height: 24,
            decoration: BoxDecoration(
                color: _isYoutube
                    ? const Color(0xFFE53935)
                    : const Color(0xFF4FC3F7),
                shape: BoxShape.circle),
            child: Icon(
                _isYoutube
                    ? Icons.play_arrow_rounded
                    : Icons.language_rounded,
                color: Colors.white, size: 16),
          ),
          const SizedBox(width: 8),
          Expanded(
              child: Text(
                  _currentTitle.isNotEmpty
                      ? _currentTitle
                      : _isMp4
                          ? _playlist[_playlistIndex].split('/').last.split('\\').last
                          : (Uri.tryParse(widget.url)?.host ?? widget.url),
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      fontWeight: FontWeight.bold),
                  overflow: TextOverflow.ellipsis)),
          // 再生速度（YouTube/mp4時）
          if (_isYoutube || _isMp4) ...[
            Text('${_playbackRate.toStringAsFixed(1)}x',
                style: const TextStyle(color: Colors.white54, fontSize: 11)),
            SizedBox(
              width: 120,
              child: SliderTheme(
                data: SliderThemeData(
                  trackHeight: 2,
                  thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
                  activeTrackColor: Colors.white.withValues(alpha: 0.5),
                  inactiveTrackColor: Colors.white.withValues(alpha: 0.1),
                  thumbColor: Colors.white,
                  overlayShape: const RoundSliderOverlayShape(overlayRadius: 10),
                ),
                child: Slider(
                  value: _playbackRate,
                  min: 1.0,
                  max: 5.0,
                  divisions: 16,
                  onChanged: _changeRate,
                ),
              ),
            ),
          ],
          // プレイリストナビゲーション
          if (_playlist.length > 1) ...[
            IconButton(
              icon: const Icon(Icons.skip_previous_rounded,
                  color: Colors.white54, size: 18),
              onPressed: _playlistIndex > 0
                  ? () {
                      setState(() {
                        _playlistIndex--;
                        _loading = true;
                      });
                      _controller.loadUrl(_toPlayableUrl(_playlist[_playlistIndex]));
                    }
                  : null,
            ),
            Text('${_playlistIndex + 1}/${_playlist.length}',
                style: const TextStyle(color: Colors.white38, fontSize: 11)),
            IconButton(
              icon: const Icon(Icons.skip_next_rounded,
                  color: Colors.white54, size: 18),
              onPressed: _playlistIndex < _playlist.length - 1
                  ? () {
                      setState(() {
                        _playlistIndex++;
                        _loading = true;
                      });
                      _controller.loadUrl(_toPlayableUrl(_playlist[_playlistIndex]));
                    }
                  : null,
            ),
          ],
          IconButton(
            icon: const Icon(Icons.close, color: Colors.white54, size: 20),
            onPressed: () => Navigator.pop(context),
          ),
        ]),
      ),
      // WebView本体
      Expanded(
        child: Stack(children: [
          if (_initialized)
            wv_win.Webview(
              _controller,
              permissionRequested: (url, kind, isUserInitiated) =>
                  wv_win.WebviewPermissionDecision.allow,
            )
          else
            const Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(
                      valueColor: AlwaysStoppedAnimation<Color>(
                          Color(0xFFE53935))),
                  SizedBox(height: 12),
                  Text('WebView2を初期化中...',
                      style: TextStyle(color: Colors.white54, fontSize: 12)),
                ],
              ),
            ),
          if (_loading && _initialized)
            const Positioned(
              top: 0, left: 0, right: 0,
              child: LinearProgressIndicator(
                  valueColor: AlwaysStoppedAnimation<Color>(
                      Color(0xFFE53935)),
                  backgroundColor: Colors.transparent),
            ),
        ]),
      ),
    ]);
  }
}


// ─── 全画面動画ページ（モバイル専用） ────────────────────────────────────────

class _FullscreenVideoPage extends StatefulWidget {
  final String url;
  final List<String> playlist;
  final int startIndex;
  const _FullscreenVideoPage({
    required this.url,
    this.playlist = const [],
    this.startIndex = 0,
  });
  @override
  State<_FullscreenVideoPage> createState() => _FullscreenVideoPageState();
}

class _FullscreenVideoPageState extends State<_FullscreenVideoPage> {
  late WebViewController _wvController;
  bool _loading = true;
  String _currentTitle = '';
  double _playbackRate = 1.0;
  bool _isYoutube = false;
  bool _isMp4 = false;
  String? _currentVideoId;
  int _playlistIndex = 0;
  late List<String> _playlist;

  static const String _focusModeCSS = '''
    ytm-mobile-topbar-renderer, #mobile-topbar, header,
    ytm-pivot-bar-renderer, .pivot-bar,
    ytm-single-column-watch-next-results-renderer > :not(ytm-item-section-renderer:first-child),
    ytm-comment-section-renderer, ytm-comments-entry-point-header-renderer,
    ytm-related-chip-cloud-renderer, ytm-watch-next-end-screen-renderer,
    ytm-compact-video-renderer, ytm-video-with-context-renderer,
    ytm-rich-section-renderer, ytm-slim-video-action-bar-renderer,
    ytm-engagement-panel-section-list-renderer,
    #secondary-inner, #below, #comments, #related, #chat,
    #meta, #info, #owner, #description, #subscribe-button,
    ytd-watch-next-secondary-results-renderer,
    .html5-endscreen,
    ytm-watch-metadata, .slim-video-metadata-section,
    .watch-action-buttons, ytm-like-button-renderer,
    ytm-menu-renderer, ytm-button-renderer,
    footer, ytm-companion-slot, ytm-banner-promo-renderer {
      display: none !important;
      visibility: hidden !important;
      height: 0 !important;
      max-height: 0 !important;
      overflow: hidden !important;
    }
    html, body { background: #000 !important; overflow: hidden !important; height: 100% !important; margin: 0 !important; padding: 0 !important; }
    /* 動画プレイヤーをビューポートの垂直中央に配置 */
    ytm-app, #app, ytm-watch, ytm-watch-flexy,
    ytm-single-column-watch-next-results-renderer {
      display: flex !important;
      flex-direction: column !important;
      justify-content: center !important;
      align-items: stretch !important;
      min-height: 100vh !important;
      background: #000 !important;
    }
    ytm-single-column-watch-next-results-renderer ytm-item-section-renderer:first-child { display: block !important; }
    .ytp-chrome-bottom { opacity: 1 !important; }

    /* ── ショート動画(/shorts/...)専用: プレイヤーをビューポート全体に拡大 ── */
    ytm-reel-shelf-renderer, ytm-reel-video-renderer,
    ytm-shorts-player-page-renderer, ytm-shorts {
      display: flex !important;
      flex-direction: column !important;
      align-items: center !important;
      justify-content: center !important;
      width: 100vw !important;
      max-width: 100vw !important;
      min-height: 100vh !important;
      background: #000 !important;
    }
    /* ショートの video 要素自体を縦いっぱいに */
    ytm-reel-video-renderer video,
    ytm-shorts-player-page-renderer video,
    ytm-shorts video,
    [class*="reel"] video,
    [class*="shorts"] video {
      width: 100vw !important;
      max-width: 100vw !important;
      height: 100vh !important;
      max-height: 100vh !important;
      object-fit: contain !important;
    }
    /* ショート動画の親プレイヤーコンテナも拡大 */
    .reel-video-in-sequence, .reel-player-overlay,
    .ytp-shorts, [class*="reel-player"], [class*="shorts-player"] {
      width: 100vw !important;
      max-width: 100vw !important;
      min-height: 100vh !important;
    }

    /* 広告スキップボタンは絶対に隠さない */
    .ytp-ad-skip-button, .ytp-ad-skip-button-modern,
    .ytp-skip-ad-button, .ytp-ad-skip-button-container,
    .ytp-ad-skip-button-slot, .ytp-ad-skip-button-text,
    button[class*="skip"], div[class*="skip-button"] {
      display: inline-block !important;
      visibility: visible !important;
      opacity: 1 !important;
      pointer-events: auto !important;
      z-index: 99999 !important;
    }
  ''';

  @override
  void initState() {
    super.initState();
    _playlist = widget.playlist.isNotEmpty ? widget.playlist : [widget.url];
    _playlistIndex = widget.startIndex.clamp(0, _playlist.length - 1);
    _loadUrl(_playlist[_playlistIndex]);
  }

  Future<void> _loadUrl(String url) async {
    _isYoutube = url.contains('youtube.com') || url.contains('youtu.be');
    _isMp4 = !_isYoutube && NodeWidget.isMp4Url(url);
    _currentVideoId = _extractVideoId(url);

    String loadTarget;
    if (_isYoutube && _currentVideoId != null) {
      loadTarget = 'https://m.youtube.com/watch?v=$_currentVideoId';
    } else if (_isMp4) {
      // ローカルファイルはBase64埋め込み（AndroidのWebViewはfile://をdata:URIからブロックするため）
      loadTarget = await _buildMp4Player(url);
    } else {
      loadTarget = url;
    }

    _wvController = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..setUserAgent(
          'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36')
      ..addJavaScriptChannel('FlutterPosition', onMessageReceived: (msg) {
        final sec = double.tryParse(msg.message);
        if (sec != null && _currentVideoId != null && mounted) {
          context.read<MindMapProvider>().saveVideoPosition(_currentVideoId!, sec);
        }
      })
      ..addJavaScriptChannel('FlutterEnded', onMessageReceived: (_) {
        // 現在の動画を視聴完了としてマーク
        if (_currentVideoId != null && mounted) {
          context.read<MindMapProvider>().markVideoFullyWatched(_currentVideoId!);
        }
        if (_playlistIndex < _playlist.length - 1 && mounted) {
          setState(() { _playlistIndex++; _loading = true; });
          _loadUrl(_playlist[_playlistIndex]);
        }
      })
      ..addJavaScriptChannel('FlutterFallback', onMessageReceived: (msg) async {
        // file://がブロックされた場合、Base64に変換して再読み込み
        if (msg.message == 'needBase64' && _isMp4) {
          final currentUrl = _playlist[_playlistIndex];
          if (!currentUrl.startsWith('http') && !currentUrl.startsWith('data:')) {
            try {
              final bytes = await File(currentUrl).readAsBytes();
              final b64 = base64Encode(bytes);
              final src = 'data:video/mp4;base64,$b64';
              _wvController.runJavaScript(
                'var v=document.getElementById("v");if(v){v.src="$src";v.load();v.play();}');
            } catch (_) {}
          }
        }
      })
      ..setNavigationDelegate(NavigationDelegate(
        onPageFinished: (u) {
          if (mounted) setState(() => _loading = false);
          _wvController.getTitle().then((t) {
            if (mounted && t != null) setState(() => _currentTitle = _cleanTitle(t));
          });
          if (_isYoutube) {
            _injectStyle();
            _injectPlaybackRate();
            _injectPositionTracker();
            _restorePosition();
          } else if (_isMp4) {
            _injectPlaybackRate();
          }
        },
        onNavigationRequest: (_) => NavigationDecision.navigate,
      ));

    if (mounted) setState(() {});
    _wvController.loadRequest(Uri.parse(loadTarget));
  }

  String? _extractVideoId(String url) {
    for (final p in [
      RegExp(r'youtu\.be/([a-zA-Z0-9_-]{11})'),
      RegExp(r'youtube\.com/watch\?.*v=([a-zA-Z0-9_-]{11})'),
      RegExp(r'youtube\.com/embed/([a-zA-Z0-9_-]{11})'),
      RegExp(r'youtube\.com/shorts/([a-zA-Z0-9_-]{11})'),
    ]) {
      final m = p.firstMatch(url);
      if (m != null) return m.group(1);
    }
    return null;
  }

  /// mp4をHTMLプレーヤーに変換。
  /// Android WebViewは loadFlutterAsset / file:// をセキュリティ上ブロックする場合があるため
  /// まず file:// を試み、ダメなら Base64 にフォールバック。
  Future<String> _buildMp4Player(String url) async {
    String videoSrc;
    if (!url.startsWith('http') && !url.startsWith('data:') &&
        !url.startsWith('file://')) {
      // ローカルファイル → file:// を優先（Base64変換は大きいファイルで遅い）
      final normalized = url.replaceAll(r'\', '/');
      videoSrc = normalized.startsWith('/')
          ? 'file://$normalized'
          : 'file:///$normalized';
    } else {
      videoSrc = url;
    }
    final escaped = videoSrc.replaceAll('"', '&quot;');
    // file://がブロックされた場合のJSフォールバック付きHTML
    final html = '''<!DOCTYPE html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<style>*{margin:0;padding:0;background:#000;}html,body{width:100%;height:100%;overflow:hidden;}
video{width:100%;height:100%;object-fit:contain;display:block;}
#loading{color:#888;font-size:14px;position:absolute;top:50%;left:50%;transform:translate(-50%,-50%);font-family:sans-serif;}
</style></head><body>
<div id="loading">読み込み中...</div>
<video id="v" controls autoplay playsinline src="$escaped">
  <source src="$escaped" type="video/mp4">
</video>
<script>
var v=document.getElementById('v');
var ld=document.getElementById('loading');
v.addEventListener('canplay',function(){ld.style.display='none';});
v.addEventListener('error',function(){
  ld.textContent='再生準備中...';
  // file://失敗時はFlutterにBase64変換をリクエスト
  if(typeof FlutterFallback!=='undefined'){FlutterFallback.postMessage('needBase64');}
});
setTimeout(function(){ld.style.display='none';},5000);
</script>
</body></html>''';
    return Uri.dataFromString(html,
        mimeType: 'text/html', encoding: const Utf8Codec()).toString();
  }

  void _injectStyle() {
    final css = _focusModeCSS.replaceAll('\n', ' ').replaceAll("'", "\\'");
    _wvController.runJavaScript('''
      (function(){
        var id="__MM_FS_STYLE__";
        if(document.getElementById(id))return;
        var s=document.createElement("style");
        s.id=id;s.textContent='$css';
        (document.head||document.documentElement).appendChild(s);
      })();
    ''');
  }

  void _injectPlaybackRate() {
    // 永続ウォッチャーをインストールして広告中・新video要素出現時にも
    // 再生倍率を維持する
    _wvController.runJavaScript('''
      (function(){
        window.__MM_RATE__ = $_playbackRate;
        function applyAll(){
          try {
            var vs = document.querySelectorAll('video');
            for (var i = 0; i < vs.length; i++) {
              if (vs[i].playbackRate !== window.__MM_RATE__) {
                vs[i].playbackRate = window.__MM_RATE__;
              }
            }
          } catch(e) {}
        }
        applyAll();
        if (window.__MM_RATE_INSTALLED__) return;
        window.__MM_RATE_INSTALLED__ = true;
        // 200msごとに常に再適用（広告終了→本編切替で新video要素が出ても追従）
        setInterval(applyAll, 200);
        // ratechange イベント時にも上書き（YouTubeが1.0に戻すのを防ぐ）
        document.addEventListener('ratechange', function(e){
          try {
            if (e.target && e.target.tagName === 'VIDEO' &&
                e.target.playbackRate !== window.__MM_RATE__) {
              e.target.playbackRate = window.__MM_RATE__;
            }
          } catch(err) {}
        }, true);
        // loadeddata 時（新動画ロード時）にも適用
        document.addEventListener('loadeddata', applyAll, true);
        document.addEventListener('play', applyAll, true);
      })();
    ''');
  }

  void _injectPositionTracker() {
    _wvController.runJavaScript('''
      (function(){
        if(window.__MM_PT__)return;window.__MM_PT__=true;
        setInterval(function(){
          try{var v=document.querySelector("video");
            if(v&&v.currentTime>0){FlutterPosition.postMessage(String(v.currentTime));
              if(v.ended)FlutterEnded.postMessage("ended");}
          }catch(e){}
        },3000);
      })();
    ''');
  }

  void _restorePosition() {
    if (_currentVideoId == null) return;
    final saved = context.read<MindMapProvider>().getVideoPosition(_currentVideoId!);
    if (saved > 3) {
      _wvController.runJavaScript('''
        (function(){
          function seek(){try{var v=document.querySelector("video");
            if(v&&v.duration>0){v.currentTime=$saved;return true;}}catch(e){}return false;}
          if(!seek()){setTimeout(seek,1000);setTimeout(seek,2500);setTimeout(seek,5000);}
        })();
      ''');
    }
  }

  void _changeRate(double rate) {
    setState(() => _playbackRate = rate);
    _injectPlaybackRate();
  }

  /// タイトルから不要なサフィックスを除去
  String _cleanTitle(String raw) {
    if (raw.isEmpty) return '';
    if (raw.startsWith('data:')) {
      final originalUrl = _playlist[_playlistIndex];
      final name = originalUrl.split('/').last.split('\\').last;
      return name.length > 60 ? '${name.substring(0, 57)}...' : name;
    }
    var cleaned = raw
        .replaceAll(RegExp(r'\s*[-–—]\s*YouTube\s*$', caseSensitive: false), '')
        .replaceAll(RegExp(r'\s*[-–—]\s*m\.youtube\.com\s*$', caseSensitive: false), '')
        .trim();
    if (cleaned.length > 80) cleaned = '${cleaned.substring(0, 77)}...';
    return cleaned;
  }

  @override
  void dispose() {
    if (_currentVideoId != null) {
      _wvController.runJavaScript('''
        try{var v=document.querySelector("video");
          if(v&&v.currentTime>0)FlutterPosition.postMessage(String(v.currentTime));}catch(e){}
      ''');
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isVideo = _isYoutube || _isMp4;
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        bottom: false,
        child: Column(children: [
          // 上部バー（不透明・WebViewと分離して重ならない）
          Container(
            color: Colors.black,
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Row(children: [
              IconButton(
                icon: const Icon(Icons.arrow_back, color: Colors.white, size: 22),
                onPressed: () => Navigator.pop(context),
              ),
              Expanded(
                child: Text(
                  _currentTitle.isNotEmpty
                      ? _currentTitle
                      : _isMp4
                          ? _playlist[_playlistIndex].split('/').last.split('\\').last
                          : (Uri.tryParse(widget.url)?.host ?? widget.url),
                  style: const TextStyle(
                      color: Colors.white, fontSize: 13,
                      fontWeight: FontWeight.w600),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              // 再生速度（YouTube/mp4時）
              if (isVideo) ...[
                Text('${_playbackRate.toStringAsFixed(1)}x',
                    style: const TextStyle(color: Colors.white54, fontSize: 11)),
                SizedBox(
                  width: 110,
                  child: SliderTheme(
                    data: SliderThemeData(
                      trackHeight: 2,
                      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
                      activeTrackColor: Colors.white.withValues(alpha: 0.5),
                      inactiveTrackColor: Colors.white.withValues(alpha: 0.15),
                      thumbColor: Colors.white,
                      overlayShape: const RoundSliderOverlayShape(overlayRadius: 10),
                    ),
                    child: Slider(
                      value: _playbackRate,
                      min: 1.0, max: 5.0, divisions: 16,
                      onChanged: _changeRate,
                    ),
                  ),
                ),
              ],
              // プレイリストナビ
              if (_playlist.length > 1) ...[
                IconButton(
                  icon: const Icon(Icons.skip_previous_rounded,
                      color: Colors.white54, size: 20),
                  onPressed: _playlistIndex > 0
                      ? () { setState(() { _playlistIndex--; _loading = true; }); _loadUrl(_playlist[_playlistIndex]); }
                      : null,
                ),
                Text('${_playlistIndex + 1}/${_playlist.length}',
                    style: const TextStyle(color: Colors.white38, fontSize: 11)),
                IconButton(
                  icon: const Icon(Icons.skip_next_rounded,
                      color: Colors.white54, size: 20),
                  onPressed: _playlistIndex < _playlist.length - 1
                      ? () { setState(() { _playlistIndex++; _loading = true; }); _loadUrl(_playlist[_playlistIndex]); }
                      : null,
                ),
              ],
            ]),
          ),
          // WebView（残り全体・バーと重ならない）
          Expanded(
            child: Stack(children: [
              WebViewWidget(
                controller: _wvController,
                gestureRecognizers: {
                  Factory<VerticalDragGestureRecognizer>(
                      () => VerticalDragGestureRecognizer()),
                },
              ),
              if (_loading)
                const Center(child: CircularProgressIndicator(
                    valueColor: AlwaysStoppedAnimation<Color>(Color(0xFFE53935)))),
            ]),
          ),
        ]),
      ),
    );
  }
}

class _WebViewSheet extends StatefulWidget {
  final String url;
  /// 連続再生用の動画URLリスト（順番に再生）
  final List<String> playlist;
  /// 最初に再生するプレイリスト内インデックス
  final int startIndex;
  const _WebViewSheet({
    required this.url,
    this.playlist = const [],
    this.startIndex = 0,
  });
  @override
  State<_WebViewSheet> createState() => _WebViewSheetState();
}

class _WebViewSheetState extends State<_WebViewSheet> {
  late WebViewController _wvController;
  bool _loading = true;
  String _currentTitle = '';
  double _playbackRate = 1.0;
  bool _isYoutube = false;
  String? _currentVideoId;
  int _playlistIndex = 0;
  late List<String> _playlist;

  static const String _focusModeCSS = '''
    ytm-mobile-topbar-renderer, #mobile-topbar, header,
    ytm-pivot-bar-renderer, .pivot-bar,
    ytm-single-column-watch-next-results-renderer > :not(ytm-item-section-renderer:first-child),
    ytm-comment-section-renderer, ytm-comments-entry-point-header-renderer,
    ytm-related-chip-cloud-renderer, ytm-watch-next-end-screen-renderer,
    ytm-compact-video-renderer, ytm-video-with-context-renderer,
    ytm-rich-section-renderer, ytm-slim-video-action-bar-renderer,
    ytm-engagement-panel-section-list-renderer,
    ytm-section-list-renderer > lazy-list > ytm-item-section-renderer ~ *,
    #secondary-inner, #below, #comments, #related, #chat,
    #meta, #info, #owner, #description, #subscribe-button,
    ytd-watch-next-secondary-results-renderer,
    ytd-comments-header-renderer, ytd-item-section-renderer,
    ytd-compact-video-renderer,
    footer, ytm-companion-slot, ytm-banner-promo-renderer,
    [layout-type="ad"],
    .ytp-ad-text-overlay,
    .ytp-ce-element, .html5-endscreen,
    ytm-watch-metadata, .slim-video-metadata-section,
    .watch-action-buttons, ytm-like-button-renderer,
    ytm-menu-renderer, ytm-button-renderer,
    .playlist-panel, ytm-playlist-panel-renderer {
      display: none !important;
      visibility: hidden !important;
      height: 0 !important;
      max-height: 0 !important;
      overflow: hidden !important;
    }
    body { background: #000 !important; overflow: hidden !important; }
    ytm-app { background: #000 !important; }
    ytm-single-column-watch-next-results-renderer ytm-item-section-renderer:first-child { display: block !important; }
    .ytp-chrome-bottom { opacity: 1 !important; }
    /* 広告スキップボタンは絶対に隠さない */
    .ytp-ad-skip-button, .ytp-ad-skip-button-modern,
    .ytp-skip-ad-button, .ytp-ad-skip-button-container,
    .ytp-ad-skip-button-slot, .ytp-ad-skip-button-text,
    .ytp-ad-player-overlay-skip-or-preview,
    button[class*="skip"], div[class*="skip-button"] {
      display: flex !important;
      visibility: visible !important;
      opacity: 1 !important;
      pointer-events: auto !important;
      z-index: 99999 !important;
    }
  ''';

  @override
  void initState() {
    super.initState();
    _playlist = widget.playlist.isNotEmpty
        ? widget.playlist
        : [widget.url];
    _playlistIndex = widget.startIndex.clamp(0, _playlist.length - 1);
    _loadUrl(_playlist[_playlistIndex]);
  }

  void _loadUrl(String url) {
    _isYoutube = url.contains('youtube.com') || url.contains('youtu.be');
    final isMp4 = !_isYoutube && NodeWidget.isMp4Url(url);
    _currentVideoId = _extractVideoIdFromUrl(url);

    // ロード先URL決定
    // YouTube → m.youtube.com/watch?v= を直接ロード（embed不使用でエラー153回避）
    // mp4 → HTMLビデオプレーヤーでラップ（ローカル・リモート両対応）
    String loadTarget;
    if (_isYoutube && _currentVideoId != null) {
      loadTarget = 'https://m.youtube.com/watch?v=$_currentVideoId';
    } else if (isMp4) {
      loadTarget = _buildMp4HtmlPlayer(url);
    } else {
      loadTarget = url;
    }

    _wvController = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..setUserAgent(
          'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36')
      ..addJavaScriptChannel('FlutterPosition',
          onMessageReceived: (msg) {
        final sec = double.tryParse(msg.message);
        if (sec != null && _currentVideoId != null && mounted) {
          context.read<MindMapProvider>()
              .saveVideoPosition(_currentVideoId!, sec);
        }
      })
      ..addJavaScriptChannel('FlutterEnded',
          onMessageReceived: (_) {
        // 現在の動画を視聴完了としてマーク
        if (_currentVideoId != null && mounted) {
          context.read<MindMapProvider>().markVideoFullyWatched(_currentVideoId!);
        }
        if (_playlistIndex < _playlist.length - 1) {
          setState(() {
            _playlistIndex++;
            _loading = true;
          });
          _loadUrl(_playlist[_playlistIndex]);
        }
      })
      ..setNavigationDelegate(NavigationDelegate(
        onPageFinished: (loadedUrl) {
          if (mounted) setState(() => _loading = false);
          _wvController.getTitle().then((title) {
            if (mounted && title != null) {
              setState(() => _currentTitle = title);
            }
          });
          if (_isYoutube) {
            _injectFocusMode();
            _injectPlaybackRate();
            _injectPositionTracker();
            _restorePosition();
          }
        },
        onNavigationRequest: (request) => NavigationDecision.navigate,
      ));

    _wvController.loadRequest(Uri.parse(loadTarget));
  }

  /// mp4をHTMLビデオプレーヤーでラップ（ローカルパス・リモートURL両対応）
  String _buildMp4HtmlPlayer(String url) {
    // ローカルファイルパスをfile://スキームに変換（Android/iOS対応）
    String src = url;
    if (!url.startsWith('http') && !url.startsWith('data:') &&
        !url.startsWith('file://')) {
      final normalized = url.replaceAll(r'\', '/');
      src = normalized.startsWith('/') ? 'file://$normalized' : 'file:///$normalized';
    }
    final escaped = src.replaceAll('"', '&quot;');
    final html = '''<!DOCTYPE html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<style>*{margin:0;padding:0;background:#000;}html,body{width:100%;height:100%;overflow:hidden;}
video{width:100%;height:100%;object-fit:contain;display:block;}
</style></head><body>
<video controls autoplay playsinline src="$escaped">
  <source src="$escaped" type="video/mp4">
</video></body></html>''';
    return Uri.dataFromString(html,
        mimeType: 'text/html', encoding: const Utf8Codec()).toString();
  }

  String? _extractVideoIdFromUrl(String url) {
    for (final p in [
      RegExp(r'youtu\.be/([a-zA-Z0-9_-]{11})'),
      RegExp(r'youtube\.com/watch\?.*v=([a-zA-Z0-9_-]{11})'),
      RegExp(r'youtube\.com/embed/([a-zA-Z0-9_-]{11})'),
      RegExp(r'youtube\.com/shorts/([a-zA-Z0-9_-]{11})'),
    ]) {
      final m = p.firstMatch(url);
      if (m != null) return m.group(1);
    }
    return null;
  }

  void _injectFocusMode() {
    final cssEscaped = _focusModeCSS.replaceAll('\n', ' ').replaceAll("'", "\\'");
    _wvController.runJavaScript('''
      (function() {
        var id = "__MM_FOCUS_STYLE__";
        if (document.getElementById(id)) return;
        var s = document.createElement("style");
        s.id = id;
        s.textContent = '$cssEscaped';
        (document.head || document.documentElement).appendChild(s);
      })();
    ''');
  }

  void _injectPlaybackRate() {
    _wvController.runJavaScript('''
      (function() {
        window.__MM_RATE__ = $_playbackRate;
        function applyAll() {
          try {
            var vs = document.querySelectorAll('video');
            for (var i = 0; i < vs.length; i++) {
              if (vs[i].playbackRate !== window.__MM_RATE__) {
                vs[i].playbackRate = window.__MM_RATE__;
              }
            }
          } catch(e) {}
        }
        applyAll();
        if (window.__MM_RATE_INSTALLED__) return;
        window.__MM_RATE_INSTALLED__ = true;
        setInterval(applyAll, 200);
        document.addEventListener('ratechange', function(e) {
          try {
            if (e.target && e.target.tagName === 'VIDEO' &&
                e.target.playbackRate !== window.__MM_RATE__) {
              e.target.playbackRate = window.__MM_RATE__;
            }
          } catch(err) {}
        }, true);
        document.addEventListener('loadeddata', applyAll, true);
        document.addEventListener('play', applyAll, true);
      })();
    ''');
  }

  /// 再生位置を定期的にFlutterに送信 + 終了検知
  void _injectPositionTracker() {
    _wvController.runJavaScript('''
      (function() {
        if (window.__MM_POS_TRACKER__) return;
        window.__MM_POS_TRACKER__ = true;
        setInterval(function() {
          try {
            var v = document.querySelector("video");
            if (v && v.currentTime > 0) {
              FlutterPosition.postMessage(String(v.currentTime));
              if (v.ended) {
                FlutterEnded.postMessage("ended");
              }
            }
          } catch(e) {}
        }, 3000);
      })();
    ''');
  }

  /// 保存済み再生位置を復元
  void _restorePosition() {
    if (_currentVideoId == null) return;
    final provider = context.read<MindMapProvider>();
    final savedPos = provider.getVideoPosition(_currentVideoId!);
    if (savedPos > 3) {
      _wvController.runJavaScript('''
        (function() {
          function seek() {
            try {
              var v = document.querySelector("video");
              if (v && v.duration > 0) {
                v.currentTime = $savedPos;
                return true;
              }
            } catch(e) {}
            return false;
          }
          if (!seek()) {
            setTimeout(seek, 1000);
            setTimeout(seek, 2500);
            setTimeout(seek, 5000);
          }
        })();
      ''');
    }
  }

  void _saveCurrentPosition() {
    if (_currentVideoId == null) return;
    _wvController.runJavaScript('''
      (function() {
        try {
          var v = document.querySelector("video");
          if (v && v.currentTime > 0) {
            FlutterPosition.postMessage(String(v.currentTime));
          }
        } catch(e) {}
      })();
    ''');
  }

  void _changeRate(double rate) {
    setState(() => _playbackRate = rate);
    _injectPlaybackRate();
  }

  @override
  void dispose() {
    // 閉じる前に位置保存
    _saveCurrentPosition();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final screenH = MediaQuery.of(context).size.height;

    return SizedBox(
      height: screenH * 0.92,
      child: Column(children: [
        // ハンドル
        Container(
          margin: const EdgeInsets.symmetric(vertical: 8),
          width: 40, height: 4,
          decoration: BoxDecoration(
              color: Colors.white24,
              borderRadius: BorderRadius.circular(2)),
        ),
        // タイトルバー
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
          child: Row(children: [
            Container(
              width: 24, height: 24,
              decoration: BoxDecoration(
                  color: _isYoutube
                      ? const Color(0xFFE53935)
                      : const Color(0xFF4FC3F7),
                  shape: BoxShape.circle),
              child: Icon(
                  _isYoutube
                      ? Icons.play_arrow_rounded
                      : Icons.language_rounded,
                  color: Colors.white, size: 16),
            ),
            const SizedBox(width: 8),
            Expanded(
                child: Text(
                    _currentTitle.isNotEmpty
                        ? _currentTitle
                        : (Uri.tryParse(widget.url)?.host ?? widget.url),
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 14,
                        fontWeight: FontWeight.bold),
                    overflow: TextOverflow.ellipsis)),
            IconButton(
              icon: const Icon(Icons.close, color: Colors.white54, size: 20),
              onPressed: () => Navigator.pop(context),
            ),
          ]),
        ),
        // WebView + 再生速度バー
        Expanded(
          child: Stack(children: [
            ClipRRect(
              borderRadius: const BorderRadius.vertical(
                  bottom: Radius.circular(20)),
              child: WebViewWidget(
                controller: _wvController,
                gestureRecognizers: {
                  Factory<VerticalDragGestureRecognizer>(
                      () => VerticalDragGestureRecognizer()),
                },
              ),
            ),
            if (_loading)
              const Center(
                  child: CircularProgressIndicator(
                      valueColor: AlwaysStoppedAnimation<Color>(
                          Color(0xFFE53935)))),
            // 再生速度バー（動画のすぐ下に固定）
            if (_isYoutube)
              Positioned(
                left: 0,
                right: 0,
                top: MediaQuery.of(context).size.width * 9 / 16 + 56,
                child: Center(
                  child: Container(
                    width: 200,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 3),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.5),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Row(children: [
                      Text('${_playbackRate.toStringAsFixed(1)}x',
                          style: TextStyle(
                              color: Colors.white.withValues(alpha: 0.55),
                              fontSize: 10,
                              fontWeight: FontWeight.w600)),
                      Expanded(
                        child: SliderTheme(
                          data: SliderThemeData(
                            trackHeight: 2,
                            thumbShape: const RoundSliderThumbShape(
                                enabledThumbRadius: 5),
                            activeTrackColor:
                                Colors.white.withValues(alpha: 0.4),
                            inactiveTrackColor:
                                Colors.white.withValues(alpha: 0.1),
                            thumbColor:
                                Colors.white.withValues(alpha: 0.7),
                            overlayShape:
                                const RoundSliderOverlayShape(
                                    overlayRadius: 10),
                          ),
                          child: Slider(
                            value: _playbackRate,
                            min: 1.0,
                            max: 5.0,
                            divisions: 16,
                            onChanged: _changeRate,
                          ),
                        ),
                      ),
                    ]),
                  ),
                ),
              ),
          ]),
        ),
      ]),
    );
  }
}

// ─── YouTube検索結果シート ────────────────────────────────────────────────────

class _YoutubeSearchSheet extends StatefulWidget {
  final String keyword;
  final int count;
  final int minMinutes;
  final int maxMinutes;
  final String searchUrl;
  final void Function(List<String> videoIds, List<String> titles) onResults;
  const _YoutubeSearchSheet({
    required this.keyword,
    required this.count,
    this.minMinutes = 0,
    this.maxMinutes = 0,
    required this.searchUrl,
    required this.onResults,
  });
  @override
  State<_YoutubeSearchSheet> createState() => _YoutubeSearchSheetState();
}

class _YoutubeSearchSheetState extends State<_YoutubeSearchSheet> {
  late final WebViewController _controller;
  bool _loading = true;
  bool _extracted = false;
  int _retryCount = 0;
  final List<String> _foundIds = [];
  final List<String> _foundTitles = [];
  final Set<String> _seenIds = {};

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..setUserAgent(
          'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36')
      ..addJavaScriptChannel('FlutterResults',
          onMessageReceived: (message) {
        if (_extracted) return;
        try {
          final parts = message.message.split('|||');
          for (final p in parts) {
            final kv = p.split(':::');
            if (kv.length == 2 && kv[0].isNotEmpty && !_seenIds.contains(kv[0])) {
              _seenIds.add(kv[0]);
              _foundIds.add(kv[0]);
              _foundTitles.add(kv[1].isEmpty ? widget.keyword : kv[1]);
            }
          }
          // 指定件数に達したら即送信
          if (_foundIds.length >= widget.count) {
            _finalize();
          }
        } catch (_) {}
      })
      ..setNavigationDelegate(NavigationDelegate(
        onPageFinished: (_) {
          if (mounted) setState(() => _loading = false);
          Future.delayed(const Duration(seconds: 2), _tryExtract);
          // 5秒後に見つかった分だけで打ち切り
          Future.delayed(const Duration(seconds: 7), () {
            if (!_extracted && _foundIds.isNotEmpty && mounted) {
              _finalize();
            }
          });
        },
      ))
      ..loadRequest(Uri.parse(widget.searchUrl));
  }

  void _finalize() {
    if (_extracted) return;
    _extracted = true;
    if (_foundIds.isNotEmpty) {
      widget.onResults(
        _foundIds.take(widget.count).toList(),
        _foundTitles.take(widget.count).toList(),
      );
      if (mounted) Navigator.pop(context);
    }
  }

  void _tryExtract() {
    if (_extracted) return;
    _retryCount++;
    final max = widget.count;
    final minSec = widget.minMinutes * 60;
    final maxSec = widget.maxMinutes > 0 ? widget.maxMinutes * 60 : 999999;
    final alreadySeen = _seenIds.map((id) => '"$id"').join(',');
    _controller.runJavaScript('''
      (function() {
        try {
          var minSec = $minSec;
          var maxSec = $maxSec;
          var already = new Set([$alreadySeen]);
          var need = $max - already.size;
          if (need <= 0) return;

          function parseDuration(text) {
            if (!text) return 0;
            text = text.trim();
            var parts = text.split(':').map(function(x){ return parseInt(x,10)||0; });
            if (parts.length === 3) return parts[0]*3600 + parts[1]*60 + parts[2];
            if (parts.length === 2) return parts[0]*60 + parts[1];
            return 0;
          }

          function getDuration(card) {
            if (!card) return 0;
            var selectors = [
              'ytm-thumbnail-overlay-time-status-renderer',
              'ytm-thumbnail-overlay-time-status-renderer span',
              '.badge-shape-wiz__text',
              'ytd-thumbnail-overlay-time-status-renderer span',
            ];
            for (var s = 0; s < selectors.length; s++) {
              try {
                var els = card.querySelectorAll(selectors[s]);
                for (var e = 0; e < els.length; e++) {
                  var t = (els[e].textContent || '').trim();
                  if (/^\\d+:\\d+/.test(t)) return parseDuration(t);
                }
              } catch(ex) {}
            }
            try {
              var al = card.querySelector('[aria-label*="minut"], [aria-label*="秒"], [aria-label*="分"]');
              if (al) {
                var label = al.getAttribute('aria-label') || '';
                var hm = label.match(/(\\d+)\\s*(?:hour|時間)/i);
                var mm = label.match(/(\\d+)\\s*(?:minut|分)/i);
                var sm = label.match(/(\\d+)\\s*(?:second|秒)/i);
                var sec = (hm ? parseInt(hm[1])*3600 : 0) + (mm ? parseInt(mm[1])*60 : 0) + (sm ? parseInt(sm[1]) : 0);
                if (sec > 0) return sec;
              }
            } catch(ex) {}
            return 0;
          }

          var cards = document.querySelectorAll(
            'ytm-video-with-context-renderer, ytm-compact-video-renderer, ytd-video-renderer, ytd-rich-item-renderer'
          );
          var results = [];
          for (var i = 0; i < cards.length && results.length < need; i++) {
            var card = cards[i];
            var link = card.querySelector('a[href*="/watch?v="]');
            if (!link) continue;
            var href = link.getAttribute('href') || '';
            var m = href.match(/[?&]v=([a-zA-Z0-9_-]{11})/);
            if (!m || already.has(m[1])) continue;

            var dur = getDuration(card);
            if (dur > 0 && (dur < minSec || dur > maxSec)) continue;

            already.add(m[1]);
            var title = '';
            try {
              var h3 = card.querySelector('h3, .title, [aria-label]');
              if (h3) title = (h3.textContent || h3.getAttribute('aria-label') || '').trim();
              if (!title) title = (link.getAttribute('aria-label') || link.textContent || '').trim();
            } catch(e) {}
            var durMin = dur > 0 ? Math.floor(dur/60) + ':' + ('0'+dur%60).slice(-2) : '';
            results.push(m[1] + ':::' + title.substring(0, 55) + (durMin ? ' ['+durMin+']' : ''));
          }
          if (results.length > 0) {
            FlutterResults.postMessage(results.join('|||'));
          }
        } catch(e) {}
      })();
    ''');
    // まだ足りなければ2秒後にリトライ（最大3回）
    if (_retryCount < 3) {
      Future.delayed(const Duration(seconds: 2), () {
        if (!_extracted && _foundIds.length < widget.count && mounted) {
          // ページを少しスクロールしてもっとカードを読み込ませる
          _controller.runJavaScript('window.scrollBy(0, 800);');
          Future.delayed(const Duration(milliseconds: 800), _tryExtract);
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final screenH = MediaQuery.of(context).size.height;
    return SizedBox(
      height: screenH * 0.7,
      child: Column(children: [
        Container(
          margin: const EdgeInsets.symmetric(vertical: 8),
          width: 40, height: 4,
          decoration: BoxDecoration(
              color: Colors.white24,
              borderRadius: BorderRadius.circular(2)),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          child: Row(children: [
            Container(
              width: 24, height: 24,
              decoration: const BoxDecoration(
                  color: Color(0xFFE53935), shape: BoxShape.circle),
              child: const Icon(Icons.search, color: Colors.white, size: 14),
            ),
            const SizedBox(width: 8),
            Expanded(
                child: Text(
                    '「${widget.keyword}」を検索中... (${widget.count}件)',
                    style: const TextStyle(
                        color: Colors.white, fontSize: 13,
                        fontWeight: FontWeight.bold),
                    overflow: TextOverflow.ellipsis)),
            if (_loading)
              const SizedBox(
                  width: 16, height: 16,
                  child: CircularProgressIndicator(
                      strokeWidth: 2,
                      valueColor: AlwaysStoppedAnimation<Color>(
                          Color(0xFFE53935)))),
            IconButton(
              icon: const Icon(Icons.close, color: Colors.white54, size: 20),
              onPressed: () => Navigator.pop(context),
            ),
          ]),
        ),
        Expanded(
          child: ClipRRect(
            borderRadius:
                const BorderRadius.vertical(bottom: Radius.circular(20)),
            child: WebViewWidget(
              controller: _controller,
              gestureRecognizers: {
                Factory<VerticalDragGestureRecognizer>(
                    () => VerticalDragGestureRecognizer()),
              },
            ),
          ),
        ),
      ]),
    );
  }
}

// ─── YouTubeプレイリスト展開シート ────────────────────────────────────────────

class _PlaylistExtractSheet extends StatefulWidget {
  final List<String> urls;
  final String playlistId;
  final bool extractPageTitle;
  final void Function(List<String> videoIds, List<String> titles, String? pageTitle, List<int> viewCounts) onResults;
  const _PlaylistExtractSheet({
    required this.urls,
    required this.playlistId,
    required this.extractPageTitle,
    required this.onResults,
  });
  @override
  State<_PlaylistExtractSheet> createState() => _PlaylistExtractSheetState();
}

class _PlaylistExtractSheetState extends State<_PlaylistExtractSheet> {
  late final WebViewController _controller;
  bool _loading = true;
  bool _finished = false;
  int _urlIndex = 0;
  // 全URLからの累積結果（順序保持・重複排除）
  final List<String> _allIds = [];
  final List<String> _allTitles = [];
  final List<int> _allViewCounts = [];
  final Set<String> _seenIds = {};
  String? _pageTitle;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..setUserAgent(
          'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36')
      ..addJavaScriptChannel('FlutterPlaylist',
          onMessageReceived: _onExtracted)
      ..addJavaScriptChannel('FlutterPageTitle',
          onMessageReceived: (msg) {
        final t = msg.message.trim();
        if (t.isNotEmpty && _pageTitle == null) {
          _pageTitle = t;
        }
      })
      ..setNavigationDelegate(NavigationDelegate(
        onPageFinished: (_) {
          if (mounted) setState(() => _loading = false);
          // 2秒待ってからJS側で全自動スクロール+抽出
          Future.delayed(const Duration(seconds: 2), _extractAll);
        },
      ))
      ..loadRequest(Uri.parse(widget.urls[_urlIndex]));
  }

  void _onExtracted(JavaScriptMessage msg) {
    if (_finished) return;
    try {
      final parts = msg.message.split('|||');
      for (final p in parts) {
        final kv = p.split(':::');
        if (kv.length >= 2 && kv[0].isNotEmpty) {
          if (_seenIds.add(kv[0])) {
            _allIds.add(kv[0]);
            _allTitles.add(kv[1].isEmpty ? 'Video' : kv[1]);
            _allViewCounts.add(kv.length >= 3 ? (int.tryParse(kv[2]) ?? -1) : -1);
          }
        }
      }
    } catch (_) {}
    _advanceOrFinish();
  }

  void _advanceOrFinish() {
    if (_finished) return;
    // 次のURLがあればロード、無ければ終了
    if (_urlIndex + 1 < widget.urls.length) {
      _urlIndex++;
      if (mounted) setState(() => _loading = true);
      _controller.loadRequest(Uri.parse(widget.urls[_urlIndex]));
    } else {
      _finished = true;
      if (_allIds.isNotEmpty || _pageTitle != null) {
        widget.onResults(_allIds, _allTitles, _pageTitle, _allViewCounts);
      }
      if (mounted) Navigator.pop(context);
    }
  }

  void _extractAll() {
    if (_finished) return;
    _controller.runJavaScript('''
      (function() {
        if (window.__MM_EXTRACT_RUNNING__) return;
        window.__MM_EXTRACT_RUNNING__ = true;

        function countVideos() {
          var links = document.querySelectorAll('a[href*="/watch?v="], a[href*="/shorts/"]');
          var seen = {};
          var count = 0;
          for (var i = 0; i < links.length; i++) {
            var href = links[i].getAttribute('href') || '';
            if (href.indexOf('list=') !== -1 && href.indexOf('index=') === -1) continue;
            var vid = '';
            var m = href.match(/[?&]v=([a-zA-Z0-9_-]{11})/);
            if (m) vid = m[1];
            else {
              var ms = href.match(/\\/shorts\\/([a-zA-Z0-9_-]{11})/);
              if (ms) vid = ms[1];
            }
            if (!vid || seen[vid]) continue;
            seen[vid] = true;
            count++;
          }
          return count;
        }

        function scrollAll(cb) {
          var lastCount = 0;
          var stable = 0;
          var attempts = 0;
          var maxAttempts = 80;

          function step() {
            attempts++;
            // ページ最下部までスクロール
            try {
              var sh = Math.max(
                document.body.scrollHeight,
                document.documentElement.scrollHeight
              );
              window.scrollTo(0, sh);
              window.scrollBy(0, 3000);
            } catch(e) {}

            setTimeout(function() {
              var c = countVideos();
              if (c > lastCount) {
                lastCount = c;
                stable = 0;
              } else {
                stable++;
              }
              // 動画が増えなくなって5サイクル経過、または80回試行で終了
              if (stable >= 5 || attempts >= maxAttempts) {
                cb();
                return;
              }
              step();
            }, 700);
          }
          step();
        }

        function extractAll() {
          try {
            var links = document.querySelectorAll('a[href*="/watch?v="], a[href*="/shorts/"]');
            var seen = {};
            var results = [];
            for (var i = 0; i < links.length; i++) {
              var href = links[i].getAttribute('href') || '';
              if (href.indexOf('list=') !== -1 && href.indexOf('index=') === -1) continue;
              var vid = '';
              var m = href.match(/[?&]v=([a-zA-Z0-9_-]{11})/);
              if (m) vid = m[1];
              else {
                var ms = href.match(/\\/shorts\\/([a-zA-Z0-9_-]{11})/);
                if (ms) vid = ms[1];
              }
              if (!vid || seen[vid]) continue;
              seen[vid] = true;
              var title = '';
              var views = '-1';
              try {
                var p = links[i].closest('ytm-playlist-video-renderer, ytm-compact-video-renderer, ytm-video-with-context-renderer, ytm-rich-item-renderer, ytm-grid-video-renderer, ytm-reel-item-renderer, ytm-shorts-lockup-view-model, ytd-playlist-video-renderer');
                if (p) {
                  var h3 = p.querySelector('h3, .title, [aria-label], .video-title, .compact-media-item-headline');
                  if (h3) title = (h3.textContent || h3.getAttribute('aria-label') || '').trim();
                  // 再生数を抽出
                  var metaEls = p.querySelectorAll('.subtitle, .metadata, span, .ytm-badge-and-byline-renderer, .compact-media-item-metadata-content');
                  for (var j = 0; j < metaEls.length; j++) {
                    var txt = (metaEls[j].textContent || '').trim();
                    var vm = txt.match(/([\d,.]+)\s*(万|億|K|M|B)?\s*(回|views|view)/i);
                    if (vm) {
                      var num = parseFloat(vm[1].replace(/,/g, ''));
                      var unit = (vm[2] || '').toUpperCase();
                      if (unit === '万') num *= 10000;
                      else if (unit === '億') num *= 100000000;
                      else if (unit === 'K') num *= 1000;
                      else if (unit === 'M') num *= 1000000;
                      else if (unit === 'B') num *= 1000000000;
                      views = '' + Math.floor(num);
                      break;
                    }
                  }
                }
                if (!title) title = (links[i].getAttribute('aria-label') || links[i].textContent || '').trim();
              } catch(e) {}
              results.push(vid + ':::' + title.substring(0, 55) + ':::' + views);
            }
            FlutterPlaylist.postMessage(results.join('|||'));
          } catch(e) {
            FlutterPlaylist.postMessage('');
          } finally {
            window.__MM_EXTRACT_RUNNING__ = false;
          }
        }

        // ページタイトル抽出を最初に試みる
        try {
          var nameEl = document.querySelector('ytm-channel-header-info-renderer h1, ytm-c4-tabbed-header-renderer h1, [class*="channel-name"] [class*="title"], meta[property="og:title"]');
          var name = '';
          if (nameEl) {
            name = (nameEl.getAttribute('content') || nameEl.textContent || '').trim();
          }
          if (!name) {
            var t = document.title || '';
            name = t.replace(/\\s*-\\s*YouTube\\s*\$/, '').replace(/\\s*-\\s*Shorts\\s*\$/, '').trim();
          }
          if (name && typeof FlutterPageTitle !== 'undefined') {
            FlutterPageTitle.postMessage(name);
          }
        } catch(e) {}

        // スクロール完了後に抽出
        scrollAll(extractAll);
      })();
    ''');
  }

  @override
  Widget build(BuildContext context) {
    final screenH = MediaQuery.of(context).size.height;
    final progress = widget.urls.length > 1
        ? ' (${_urlIndex + 1}/${widget.urls.length})'
        : '';
    return SizedBox(
      height: screenH * 0.7,
      child: Column(children: [
        Container(
          margin: const EdgeInsets.symmetric(vertical: 8),
          width: 40, height: 4,
          decoration: BoxDecoration(
              color: Colors.white24,
              borderRadius: BorderRadius.circular(2)),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          child: Row(children: [
            Container(
              width: 24, height: 24,
              decoration: const BoxDecoration(
                  color: Color(0xFFE53935), shape: BoxShape.circle),
              child: const Icon(Icons.playlist_play_rounded,
                  color: Colors.white, size: 16),
            ),
            const SizedBox(width: 8),
            Expanded(
                child: Text('動画を取得中...$progress',
                    style: const TextStyle(
                        color: Colors.white, fontSize: 13,
                        fontWeight: FontWeight.bold))),
            if (_loading)
              const SizedBox(
                  width: 16, height: 16,
                  child: CircularProgressIndicator(
                      strokeWidth: 2,
                      valueColor: AlwaysStoppedAnimation<Color>(
                          Color(0xFFE53935)))),
            IconButton(
              icon: const Icon(Icons.close, color: Colors.white54, size: 20),
              onPressed: () {
                _finished = true;
                if (_allIds.isNotEmpty || _pageTitle != null) {
                  widget.onResults(_allIds, _allTitles, _pageTitle, _allViewCounts);
                }
                Navigator.pop(context);
              },
            ),
          ]),
        ),
        Expanded(
          child: ClipRRect(
            borderRadius:
                const BorderRadius.vertical(bottom: Radius.circular(20)),
            child: WebViewWidget(
              controller: _controller,
              gestureRecognizers: {
                Factory<VerticalDragGestureRecognizer>(
                    () => VerticalDragGestureRecognizer()),
              },
            ),
          ),
        ),
      ]),
    );
  }
}

// ─── Drawer タイル ────────────────────────────────────────────────────────────

// ─── チャンネル設定ダイアログ ─────────────────────────────────────────────

class _ChannelSettingsDialog extends StatefulWidget {
  final MindMapProvider provider;
  const _ChannelSettingsDialog({required this.provider});
  @override
  State<_ChannelSettingsDialog> createState() => _ChannelSettingsDialogState();
}

class _ChannelSettingsDialogState extends State<_ChannelSettingsDialog> {
  late bool _autoDelete;
  late int _limit;
  late int _minViews;
  late TextEditingController _includeCtrl;
  late TextEditingController _excludeCtrl;
  late TextEditingController _minViewsCtrl;
  late TextEditingController _limitCtrl;
  bool _showFilters = false;

  @override
  void initState() {
    super.initState();
    _autoDelete = widget.provider.autoDeleteWatched;
    _limit = widget.provider.unwatchedLimit;
    _minViews = widget.provider.minViewCount;
    _includeCtrl =
        TextEditingController(text: widget.provider.includeKeywords);
    _excludeCtrl =
        TextEditingController(text: widget.provider.excludeKeywords);
    _minViewsCtrl =
        TextEditingController(text: _minViews > 0 ? '$_minViews' : '');
    _limitCtrl = TextEditingController(text: '$_limit');
  }

  @override
  void dispose() {
    _includeCtrl.dispose();
    _excludeCtrl.dispose();
    _minViewsCtrl.dispose();
    _limitCtrl.dispose();
    super.dispose();
  }

  void _saveAndPop(String mode) {
    // 設定を保存
    widget.provider.setAutoDeleteWatched(_autoDelete);
    final lim = int.tryParse(_limitCtrl.text) ?? 5;
    widget.provider.setUnwatchedLimit(lim);
    final mv = int.tryParse(_minViewsCtrl.text) ?? 0;
    widget.provider.setMinViewCount(mv);
    widget.provider.setIncludeKeywords(_includeCtrl.text.trim());
    widget.provider.setExcludeKeywords(_excludeCtrl.text.trim());
    Navigator.pop(context, mode);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: const Color(0xFF2A2A3E),
      titlePadding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
      contentPadding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
      actionsPadding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
      title: Row(children: [
        Container(
          width: 28,
          height: 28,
          decoration: const BoxDecoration(
              color: Color(0xFFE53935), shape: BoxShape.circle),
          child: const Icon(Icons.video_library_rounded,
              color: Colors.white, size: 18),
        ),
        const SizedBox(width: 10),
        const Text('チャンネルから取得',
            style: TextStyle(color: Colors.white, fontSize: 16)),
      ]),
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          // ── モード選択ボタン（一番上）──
          _ChannelModeBtn(
            icon: Icons.video_collection_rounded,
            label: '本編 + ショート両方',
            color: const Color(0xFFBA68C8),
            onTap: () => _saveAndPop('both'),
          ),
          const SizedBox(height: 8),
          _ChannelModeBtn(
            icon: Icons.movie_rounded,
            label: '本編動画のみ',
            color: const Color(0xFF4FC3F7),
            onTap: () => _saveAndPop('videos'),
          ),
          const SizedBox(height: 8),
          _ChannelModeBtn(
            icon: Icons.smart_display_rounded,
            label: 'ショート動画のみ',
            color: const Color(0xFFE53935),
            onTap: () => _saveAndPop('shorts'),
          ),

          const SizedBox(height: 16),
          const Divider(color: Colors.white12, height: 1),
          const SizedBox(height: 8),

          // ── 自動削除モード ──
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => setState(() => _autoDelete = !_autoDelete),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(children: [
                Icon(
                  _autoDelete
                      ? Icons.auto_delete_rounded
                      : Icons.auto_delete_outlined,
                  color: _autoDelete
                      ? const Color(0xFF43B97F)
                      : Colors.white38,
                  size: 20,
                ),
                const SizedBox(width: 10),
                const Expanded(
                  child: Text('視聴済みノード自動削除',
                      style: TextStyle(color: Colors.white, fontSize: 13)),
                ),
                Switch(
                  value: _autoDelete,
                  activeColor: const Color(0xFF43B97F),
                  onChanged: (v) => setState(() => _autoDelete = v),
                ),
              ]),
            ),
          ),
          if (_autoDelete) ...[
            Padding(
              padding: const EdgeInsets.only(left: 30),
              child: Row(children: [
                const Text('常に表示:',
                    style: TextStyle(color: Colors.white54, fontSize: 12)),
                const SizedBox(width: 8),
                SizedBox(
                  width: 50,
                  child: TextField(
                    controller: _limitCtrl,
                    keyboardType: TextInputType.number,
                    style: const TextStyle(
                        color: Colors.white, fontSize: 13),
                    decoration: const InputDecoration(
                      isDense: true,
                      contentPadding:
                          EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                      border: OutlineInputBorder(),
                      enabledBorder: OutlineInputBorder(
                          borderSide: BorderSide(color: Colors.white24)),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                const Text('件',
                    style: TextStyle(color: Colors.white54, fontSize: 12)),
              ]),
            ),
            const SizedBox(height: 4),
          ],

          const SizedBox(height: 4),

          // ── フィルター設定（折りたたみ）──
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => setState(() => _showFilters = !_showFilters),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(children: [
                Icon(
                  Icons.filter_alt_rounded,
                  color: (_minViewsCtrl.text.isNotEmpty &&
                              _minViewsCtrl.text != '0') ||
                          _includeCtrl.text.isNotEmpty ||
                          _excludeCtrl.text.isNotEmpty
                      ? const Color(0xFFFFB74D)
                      : Colors.white38,
                  size: 20,
                ),
                const SizedBox(width: 10),
                const Expanded(
                  child: Text('フィルター設定',
                      style: TextStyle(color: Colors.white, fontSize: 13)),
                ),
                Icon(
                  _showFilters
                      ? Icons.expand_less
                      : Icons.expand_more,
                  color: Colors.white38,
                  size: 20,
                ),
              ]),
            ),
          ),
          if (_showFilters) ...[
            // 最低再生数
            Padding(
              padding: const EdgeInsets.only(left: 4, bottom: 8),
              child: Row(children: [
                const Icon(Icons.visibility_rounded,
                    color: Colors.white38, size: 16),
                const SizedBox(width: 8),
                const Text('最低再生数:',
                    style: TextStyle(color: Colors.white54, fontSize: 12)),
                const SizedBox(width: 8),
                SizedBox(
                  width: 90,
                  child: TextField(
                    controller: _minViewsCtrl,
                    keyboardType: TextInputType.number,
                    style:
                        const TextStyle(color: Colors.white, fontSize: 13),
                    decoration: const InputDecoration(
                      isDense: true,
                      hintText: '0',
                      hintStyle: TextStyle(color: Colors.white24),
                      contentPadding:
                          EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                      border: OutlineInputBorder(),
                      enabledBorder: OutlineInputBorder(
                          borderSide: BorderSide(color: Colors.white24)),
                    ),
                  ),
                ),
              ]),
            ),
            // 一致ワード
            Padding(
              padding: const EdgeInsets.only(left: 4, bottom: 8),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Icon(Icons.check_circle_outline_rounded,
                      color: Color(0xFF43B97F), size: 16),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _includeCtrl,
                    style:
                        const TextStyle(color: Colors.white, fontSize: 13),
                    decoration: const InputDecoration(
                      isDense: true,
                      labelText: '一致ワード（カンマ区切り）',
                      labelStyle:
                          TextStyle(color: Colors.white38, fontSize: 12),
                      hintText: '例: 解説,レビュー',
                      hintStyle: TextStyle(color: Colors.white24, fontSize: 11),
                      contentPadding:
                          EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                      border: OutlineInputBorder(),
                      enabledBorder: OutlineInputBorder(
                          borderSide: BorderSide(color: Colors.white24)),
                    ),
                  ),
                ),
              ]),
            ),
            // 除外ワード
            Padding(
              padding: const EdgeInsets.only(left: 4, bottom: 4),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Icon(Icons.block_rounded,
                      color: Color(0xFFE53935), size: 16),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _excludeCtrl,
                    style:
                        const TextStyle(color: Colors.white, fontSize: 13),
                    decoration: const InputDecoration(
                      isDense: true,
                      labelText: '除外ワード（カンマ区切り）',
                      labelStyle:
                          TextStyle(color: Colors.white38, fontSize: 12),
                      hintText: '例: CM,広告,PR',
                      hintStyle: TextStyle(color: Colors.white24, fontSize: 11),
                      contentPadding:
                          EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                      border: OutlineInputBorder(),
                      enabledBorder: OutlineInputBorder(
                          borderSide: BorderSide(color: Colors.white24)),
                    ),
                  ),
                ),
              ]),
            ),
          ],
        ]),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('キャンセル',
                style: TextStyle(color: Colors.white54))),
      ],
    );
  }
}

// ─── チャンネルモード選択ボタン ────────────────────────────────────────────

class _ChannelModeBtn extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;
  const _ChannelModeBtn({
    required this.icon,
    required this.label,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 240,
      child: Material(
        color: color.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: Row(children: [
              Icon(icon, color: color, size: 20),
              const SizedBox(width: 12),
              Expanded(
                child: Text(label,
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 14,
                        fontWeight: FontWeight.w600)),
              ),
              Icon(Icons.chevron_right, color: color, size: 20),
            ]),
          ),
        ),
      ),
    );
  }
}

class _DrawerTile extends StatelessWidget {
  final int index;
  final dynamic page;
  final bool isActive;
  final bool isAutoSync;
  final VoidCallback onTap, onRename;
  final VoidCallback? onDelete;
  final VoidCallback? onToggleAutoSync;
  final String? sizeText;
  final String? shortcutLabel;
  const _DrawerTile(
      {super.key,
      required this.index,
      required this.page,
      required this.isActive,
      required this.onTap,
      required this.onRename,
      this.onDelete,
      this.isAutoSync = false,
      this.onToggleAutoSync,
      this.sizeText,
      this.shortcutLabel});
  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: isActive
            ? const Color(0xFF6C63FF).withValues(alpha: 0.18)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        border: isActive
            ? Border.all(
                color: const Color(0xFF6C63FF).withValues(alpha: 0.4))
            : null,
      ),
      child: ListTile(
        dense: true,
        contentPadding: const EdgeInsets.only(left: 4, right: 4),
        leading: SizedBox(
          width: 40,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              ReorderableDragStartListener(
                index: index,
                child: const MouseRegion(
                  cursor: SystemMouseCursors.grab,
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 2, vertical: 8),
                    child: Icon(Icons.drag_indicator,
                        size: 16, color: Colors.white30),
                  ),
                ),
              ),
              Icon(isActive ? Icons.map : Icons.map_outlined,
                  size: 16,
                  color:
                      isActive ? const Color(0xFF6C63FF) : Colors.white38),
            ],
          ),
        ),
        title: Text(page.name,
            style: TextStyle(
              color: isActive ? Colors.white : Colors.white60,
              fontSize: 13,
              fontWeight: isActive ? FontWeight.bold : FontWeight.normal,
            ),
            overflow: TextOverflow.ellipsis),
        subtitle: Row(children: [
          Text('${page.nodes.length} ノード',
              style: const TextStyle(color: Colors.white30, fontSize: 10)),
          if (sizeText != null) ...[
            const Text(' · ',
                style: TextStyle(color: Colors.white24, fontSize: 10)),
            const Icon(Icons.data_usage_rounded,
                size: 9, color: Colors.white38),
            const SizedBox(width: 2),
            Text(sizeText!,
                style: const TextStyle(
                    color: Colors.white54,
                    fontSize: 10,
                    fontWeight: FontWeight.w600)),
          ],
        ]),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (shortcutLabel != null)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                margin: const EdgeInsets.only(right: 2),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.white12),
                ),
                child: Text(shortcutLabel!,
                    style: const TextStyle(
                        color: Colors.white38,
                        fontSize: 9,
                        fontWeight: FontWeight.w600)),
              ),
            if (onToggleAutoSync != null)
              GestureDetector(
                onTap: onToggleAutoSync,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Icon(
                    isAutoSync ? Icons.cloud_done_rounded : Icons.cloud_off_rounded,
                    size: 16,
                    color: isAutoSync
                        ? const Color(0xFF43B97F)
                        : Colors.white24,
                  ),
                ),
              ),
            PopupMenuButton<String>(
          padding: EdgeInsets.zero,
          iconSize: 16,
          icon:
              const Icon(Icons.more_vert, color: Colors.white30, size: 16),
          color: const Color(0xFF2A2A3E),
          onSelected: (v) {
            if (v == 'rename') onRename();
            if (v == 'delete') onDelete?.call();
          },
          itemBuilder: (_) => [
            const PopupMenuItem(
                value: 'rename',
                child: Text('名前を変更',
                    style: TextStyle(color: Colors.white, fontSize: 13))),
            if (onDelete != null)
              const PopupMenuItem(
                  value: 'delete',
                  child: Text('削除',
                      style:
                          TextStyle(color: Colors.redAccent, fontSize: 13))),
          ],
        ),
          ],
        ),
        onTap: onTap,
      ),
    );
  }
}

// ─── グリッド背景 ─────────────────────────────────────────────────────────────

// ─── グループ背景ペインター（付箋風にノードの後ろに表示）──────────────────────

class _GroupBackgroundPainter extends CustomPainter {
  final Map<String, Set<String>> groups;
  final Map<String, MindMapNode> nodes;
  final Map<String, int> colorOverrides;
  final Map<String, double> fontSizeOverrides;
  final Map<String, String> fontFamilyOverrides;
  final Map<String, List<double>> paddingOverrides;

  static const groupColors = [
    Color(0xFFFFB347), // オレンジ
    Color(0xFF4FC3F7), // 水色
    Color(0xFF43B97F), // 緑
    Color(0xFFBA68C8), // 紫
    Color(0xFFFF6B6B), // 赤
    Color(0xFF90CAF9), // 薄青
    Color(0xFFE6EE9C), // 黄緑
    Color(0xFFFFAB91), // サーモン
  ];

  _GroupBackgroundPainter({
    required this.groups,
    required this.nodes,
    this.colorOverrides = const {},
    this.fontSizeOverrides = const {},
    this.fontFamilyOverrides = const {},
    this.paddingOverrides = const {},
  });

  /// グループのバウンディングボックス情報を計算
  static List<_GroupBounds> computeBounds(
      Map<String, Set<String>> groups, Map<String, MindMapNode> nodes,
      [Map<String, int> colorOverrides = const {},
       Map<String, double> fontSizeOverrides = const {},
       Map<String, String> fontFamilyOverrides = const {},
       Map<String, List<double>> paddingOverrides = const {}]) {
    final result = <_GroupBounds>[];
    int colorIdx = 0;
    for (final entry in groups.entries) {
      final validIds = <String>{};
      for (final id in entry.value) {
        if (nodes.containsKey(id)) validIds.add(id);
      }
      if (validIds.isEmpty) { colorIdx++; continue; }

      double minX = double.infinity, minY = double.infinity;
      double maxX = double.negativeInfinity, maxY = double.negativeInfinity;
      for (final id in validIds) {
        final n = nodes[id]!;
        if (n.position.dx < minX) minX = n.position.dx;
        if (n.position.dy < minY) minY = n.position.dy;
        final right = n.position.dx + n.width;
        final bottom = n.position.dy + n.visualHeight;
        if (right > maxX) maxX = right;
        if (bottom > maxY) maxY = bottom;
      }
      // ユーザー指定の追加パディング
      final pad = paddingOverrides[entry.key] ?? const [0.0, 0.0, 0.0, 0.0];
      if (pad.length >= 4) {
        minX -= pad[0];
        minY -= pad[1];
        maxX += pad[2];
        maxY += pad[3];
      }
      final overrideIdx = colorOverrides[entry.key];
      final ci = (overrideIdx != null && overrideIdx >= 0)
          ? overrideIdx
          : colorIdx;
      final color = groupColors[ci % groupColors.length];
      colorIdx++;
      result.add(_GroupBounds(
        name: entry.key,
        nodeIds: validIds,
        minX: minX, minY: minY, maxX: maxX, maxY: maxY,
        color: color,
        fontSize: fontSizeOverrides[entry.key] ?? 13.0,
        fontFamily: fontFamilyOverrides[entry.key] ?? '',
      ));
    }
    return result;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = computeBounds(groups, nodes, colorOverrides,
        fontSizeOverrides, fontFamilyOverrides, paddingOverrides);
    const pad = 14.0;
    const labelH = 26.0;

    for (final b in bounds) {
      final color = b.color;
      final hasName = b.name.isNotEmpty;
      // 長い名前の折り返し行数に応じて上部パディングを動的に計算
      double dynamicLabelH = labelH;
      if (hasName) {
        final boxW = ((b.maxX + pad) - (b.minX - pad)).clamp(80.0, 400.0);
        final tp = TextPainter(
          text: TextSpan(
            text: b.name,
            style: TextStyle(
                fontSize: b.fontSize, fontWeight: FontWeight.w700,
                fontFamily: b.fontFamily.isNotEmpty ? b.fontFamily : null),
          ),
          textDirection: TextDirection.ltr,
          maxLines: 4,
        )..layout(maxWidth: boxW);
        dynamicLabelH = (tp.height + 8).clamp(labelH, labelH * 4);
      }
      final topPad = hasName ? (pad + dynamicLabelH) : pad;

      // ── 外枠（バウンディングボックス） ──
      final outerRect = RRect.fromLTRBR(
        b.minX - pad, b.minY - topPad,
        b.maxX + pad, b.maxY + pad,
        const Radius.circular(14),
      );
      final bgPaint = Paint()
        ..color = color.withValues(alpha: 0.06)
        ..style = PaintingStyle.fill;
      canvas.drawRRect(outerRect, bgPaint);
      final borderPaint = Paint()
        ..color = color.withValues(alpha: 0.3)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5;
      canvas.drawRRect(outerRect, borderPaint);

      // ── ラベル（名前がある場合のみ・上中央にテキストのみ、長い名前は折り返し）──
      if (hasName) {
        final boxW = (b.maxX + pad) - (b.minX - pad);
        final maxLabelW = boxW.clamp(80.0, 400.0);
        final boxCenterX = (b.minX - pad + b.maxX + pad) / 2;
        final textPainter = TextPainter(
          text: TextSpan(
            text: b.name,
            style: TextStyle(
              color: color.withValues(alpha: 0.9),
              fontSize: b.fontSize,
              fontWeight: FontWeight.w700,
              fontFamily: b.fontFamily.isNotEmpty ? b.fontFamily : null,
              letterSpacing: 0.5,
            ),
          ),
          textDirection: TextDirection.ltr,
          maxLines: 4,
        )..layout(maxWidth: maxLabelW);
        // ラベルエリアを実際のテキスト高さに合わせて中央揃え
        final actualLabelH = textPainter.height + 4;
        final topOffset = (dynamicLabelH - actualLabelH) / 2;
        textPainter.paint(canvas, Offset(
          boxCenterX - textPainter.width / 2,
          b.minY - topPad + topOffset.clamp(0.0, double.infinity),
        ));
      }
    }
  }

  double _measureTextWidth(String text, double fontSize) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(fontSize: fontSize, fontWeight: FontWeight.w700),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    return tp.width;
  }

  @override
  bool shouldRepaint(_GroupBackgroundPainter old) =>
      old.groups != groups || old.nodes != nodes;
}

/// グループのバウンディングボックス情報
class _GroupBounds {
  final String name;
  final Set<String> nodeIds;
  final double minX, minY, maxX, maxY;
  final Color color;
  final double fontSize;
  final String fontFamily;
  const _GroupBounds({
    required this.name, required this.nodeIds,
    required this.minX, required this.minY,
    required this.maxX, required this.maxY,
    required this.color,
    this.fontSize = 13.0,
    this.fontFamily = '',
  });
}

/// ノードの上に描画：非メンバーノードにグループ外であることを示す枠を描く
class _GroupForegroundPainter extends CustomPainter {
  final Map<String, Set<String>> groups;
  final Map<String, MindMapNode> nodes;
  final Map<String, int> colorOverrides;

  _GroupForegroundPainter({
    required this.groups,
    required this.nodes,
    this.colorOverrides = const {},
  });

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = _GroupBackgroundPainter.computeBounds(groups, nodes, colorOverrides);
    const pad = 14.0;

    for (final b in bounds) {
      final color = b.color;
      final boxRect = Rect.fromLTRB(
          b.minX - pad, b.minY - pad, b.maxX + pad, b.maxY + pad);

      for (final entry in nodes.entries) {
        if (b.nodeIds.contains(entry.key)) continue;
        final n = entry.value;
        final nodeRect = Rect.fromLTWH(
            n.position.dx, n.position.dy, n.width, n.visualHeight);
        if (!boxRect.overlaps(nodeRect)) continue;

        // ノード形状に合った外枠のみ（18 = NodeWidgetと同じ角丸）
        final nrr = RRect.fromRectAndRadius(
            nodeRect, const Radius.circular(18));
        final borderPaint = Paint()
          ..color = color.withValues(alpha: 0.8)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.5;
        canvas.drawRRect(nrr, borderPaint);
      }
    }
  }

  @override
  bool shouldRepaint(_GroupForegroundPainter old) =>
      old.groups != groups || old.nodes != nodes;
}

class _GridPainter extends CustomPainter {
  final bool isDesktop;
  const _GridPainter({this.isDesktop = false});

  @override
  void paint(Canvas canvas, Size size) {
    // デスクトップ: 大マス160px（太め）+ 小マス40px（薄い補助線）
    // モバイル: 40px のみ
    if (isDesktop) {
      // 補助グリッド 40px（薄い）
      final subPaint = Paint()
        ..color = Colors.white.withValues(alpha: 0.04)
        ..strokeWidth = 0.5;
      const subStep = 40.0;
      for (double x = 0; x <= size.width; x += subStep) {
        canvas.drawLine(Offset(x, 0), Offset(x, size.height), subPaint);
      }
      for (double y = 0; y <= size.height; y += subStep) {
        canvas.drawLine(Offset(0, y), Offset(size.width, y), subPaint);
      }
      // メイングリッド 160px（しっかり見える）
      final mainPaint = Paint()
        ..color = Colors.white.withValues(alpha: 0.11)
        ..strokeWidth = 1.0;
      const mainStep = 160.0;
      for (double x = 0; x <= size.width; x += mainStep) {
        canvas.drawLine(Offset(x, 0), Offset(x, size.height), mainPaint);
      }
      for (double y = 0; y <= size.height; y += mainStep) {
        canvas.drawLine(Offset(0, y), Offset(size.width, y), mainPaint);
      }
    } else {
      final paint = Paint()
        ..color = Colors.white.withValues(alpha: 0.07)
        ..strokeWidth = 1;
      const step = 40.0;
      for (double x = 0; x <= size.width; x += step) {
        canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
      }
      for (double y = 0; y <= size.height; y += step) {
        canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_GridPainter old) => old.isDesktop != isDesktop;
}

// ─── 範囲選択矩形ペインター ───────────────────────────────────────────────────

class _RangeSelectionPainter extends CustomPainter {
  final Offset start;
  final Offset end;

  _RangeSelectionPainter({required this.start, required this.end});

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromPoints(start, end);

    // 半透明の塗りつぶし
    final fillPaint = Paint()
      ..color = const Color(0xFF4FC3F7).withValues(alpha: 0.12)
      ..style = PaintingStyle.fill;
    canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(4)), fillPaint);

    // 枠線（ダッシュ風に点線で描画）
    final borderPaint = Paint()
      ..color = const Color(0xFF4FC3F7).withValues(alpha: 0.7)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(4)), borderPaint);
  }

  @override
  bool shouldRepaint(_RangeSelectionPainter old) =>
      old.start != start || old.end != end;
}

// ─── プレイリスト続き読み込み用データ ─────────────────────────────────────────

class _PlaylistLoadMoreData {
  final String playlistId;
  final List<String> videoIds;
  final List<String> titles;
  final Offset basePos;
  final int nextStart;
  final String parentId;

  const _PlaylistLoadMoreData({
    required this.playlistId,
    required this.videoIds,
    required this.titles,
    required this.basePos,
    required this.nextStart,
    required this.parentId,
  });
}

// ─── PC版（webview_windows）YouTube検索シート ─────────────────────────────────

class _WindowsYoutubeSearchSheet extends StatefulWidget {
  final String keyword;
  final int count;
  final int minMinutes;
  final int maxMinutes;
  final String searchUrl;
  final void Function(List<String> videoIds, List<String> titles) onResults;
  const _WindowsYoutubeSearchSheet({
    required this.keyword,
    required this.count,
    this.minMinutes = 0,
    this.maxMinutes = 0,
    required this.searchUrl,
    required this.onResults,
  });
  @override
  State<_WindowsYoutubeSearchSheet> createState() =>
      _WindowsYoutubeSearchSheetState();
}

class _WindowsYoutubeSearchSheetState
    extends State<_WindowsYoutubeSearchSheet> {
  final wv_win.WebviewController _controller = wv_win.WebviewController();
  bool _initialized = false;
  bool _loading = true;
  bool _extracted = false;
  int _retryCount = 0;
  final List<String> _foundIds = [];
  final List<String> _foundTitles = [];
  final Set<String> _seenIds = {};

  @override
  void initState() {
    super.initState();
    _initController();
  }

  Future<void> _initController() async {
    try {
      await _controller.initialize();
      // URLスキーム経由で検索結果を受信
      _controller.url.listen((url) {
        if (url == null || !url.startsWith('flutter-results://')) return;
        if (_extracted) return;
        try {
          final decoded = Uri.decodeComponent(
              url.replaceFirst('flutter-results://', ''));
          final parts = decoded.split('|||');
          for (final p in parts) {
            final kv = p.split(':::');
            if (kv.length == 2 && kv[0].isNotEmpty &&
                !_seenIds.contains(kv[0])) {
              _seenIds.add(kv[0]);
              _foundIds.add(kv[0]);
              _foundTitles.add(kv[1].isEmpty ? widget.keyword : kv[1]);
            }
          }
          if (_foundIds.length >= widget.count) _finalize();
        } catch (_) {}
      });
      _controller.loadingState.listen((state) {
        if (!mounted) return;
        setState(() => _loading = state == wv_win.LoadingState.loading);
        if (state == wv_win.LoadingState.navigationCompleted) {
          Future.delayed(const Duration(seconds: 2), _tryExtract);
          Future.delayed(const Duration(seconds: 7), () {
            if (!_extracted && _foundIds.isNotEmpty && mounted) _finalize();
          });
        }
      });
      await _controller.loadUrl(widget.searchUrl);
      if (mounted) setState(() => _initialized = true);
    } catch (_) {}
  }

  void _finalize() {
    if (_extracted) return;
    _extracted = true;
    if (_foundIds.isNotEmpty) {
      widget.onResults(
        _foundIds.take(widget.count).toList(),
        _foundTitles.take(widget.count).toList(),
      );
      if (mounted) Navigator.pop(context);
    }
  }

  Future<void> _tryExtract() async {
    if (_extracted || !mounted) return;
    _retryCount++;
    final minSec = widget.minMinutes * 60;
    final maxSec = widget.maxMinutes > 0 ? widget.maxMinutes * 60 : 999999;
    final alreadySeen = _seenIds.map((id) => '"$id"').join(',');
    final max = widget.count;

    // JavaScript実行してURLリストを取得する
    // webview_windowsはJSチャンネルがないのでpostMessageの代わりにURLスキームを使う
    try {
      await _controller.executeScript('''
        (function() {
          try {
            var minSec = $minSec;
            var maxSec = $maxSec;
            var already = new Set([$alreadySeen]);
            var need = $max - already.size;
            if (need <= 0) return;

            function parseDuration(text) {
              if (!text) return 0;
              text = text.trim();
              var parts = text.split(':').map(function(x){ return parseInt(x,10)||0; });
              if (parts.length === 3) return parts[0]*3600 + parts[1]*60 + parts[2];
              if (parts.length === 2) return parts[0]*60 + parts[1];
              return 0;
            }

            function getDuration(card) {
              var selectors = [
                'ytd-thumbnail-overlay-time-status-renderer span',
                '.badge-shape-wiz__text',
                'span.style-scope.ytd-thumbnail-overlay-time-status-renderer',
              ];
              for (var s = 0; s < selectors.length; s++) {
                var els = card.querySelectorAll(selectors[s]);
                for (var e = 0; e < els.length; e++) {
                  var t = (els[e].textContent || '').trim();
                  if (/^\\d+:\\d+/.test(t)) return parseDuration(t);
                }
              }
              return 0;
            }

            var cards = document.querySelectorAll(
              'ytd-video-renderer, ytd-rich-item-renderer'
            );
            var results = [];
            for (var i = 0; i < cards.length && results.length < need; i++) {
              var card = cards[i];
              var link = card.querySelector('a[href*="/watch?v="]');
              if (!link) continue;
              var href = link.getAttribute('href') || '';
              var m = href.match(/[?&]v=([a-zA-Z0-9_-]{11})/);
              if (!m || already.has(m[1])) continue;

              var dur = getDuration(card);
              if (dur > 0 && (dur < minSec || dur > maxSec)) continue;

              already.add(m[1]);
              var title = '';
              try {
                var h3 = card.querySelector('#video-title, h3, .title');
                if (h3) title = (h3.textContent || h3.getAttribute('aria-label') || '').trim();
                if (!title) title = (link.getAttribute('aria-label') || '').trim();
              } catch(e) {}
              var durMin = dur > 0 ? Math.floor(dur/60) + ':' + ('0'+dur%60).slice(-2) : '';
              results.push(m[1] + ':::' + title.substring(0, 55) + (durMin ? ' ['+durMin+']' : ''));
            }
            if (results.length > 0) {
              // URLスキームでFlutterに送信
              window.location.href = 'flutter-results://' + encodeURIComponent(results.join('|||'));
            }
          } catch(e) {}
        })();
      ''');
    } catch (_) {}

    if (_retryCount < 4) {
      Future.delayed(const Duration(seconds: 2), () {
        if (!_extracted && _foundIds.length < widget.count && mounted) {
          _controller.executeScript('window.scrollBy(0, 800);').catchError((_) {});
          Future.delayed(const Duration(milliseconds: 800), _tryExtract);
        }
      });
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(children: [
      Container(
        color: const Color(0xFF1A1A2E),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(children: [
          Container(
            width: 24, height: 24,
            decoration: const BoxDecoration(
                color: Color(0xFFE53935), shape: BoxShape.circle),
            child: const Icon(Icons.search, color: Colors.white, size: 14),
          ),
          const SizedBox(width: 8),
          Expanded(
              child: Text(
                  '「${widget.keyword}」を検索中... (${widget.count}件)',
                  style: const TextStyle(
                      color: Colors.white, fontSize: 13,
                      fontWeight: FontWeight.bold),
                  overflow: TextOverflow.ellipsis)),
          if (_loading)
            const SizedBox(
                width: 16, height: 16,
                child: CircularProgressIndicator(
                    strokeWidth: 2,
                    valueColor: AlwaysStoppedAnimation<Color>(
                        Color(0xFFE53935)))),
          IconButton(
            icon: const Icon(Icons.close, color: Colors.white54, size: 20),
            onPressed: () => Navigator.pop(context),
          ),
        ]),
      ),
      if (_loading && !_initialized)
        const Expanded(
          child: Center(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              CircularProgressIndicator(
                  valueColor: AlwaysStoppedAnimation<Color>(Color(0xFFE53935))),
              SizedBox(height: 12),
              Text('WebView2を初期化中...',
                  style: TextStyle(color: Colors.white54, fontSize: 12)),
            ]),
          ),
        )
      else if (_initialized)
        Expanded(
          child: Stack(children: [
            wv_win.Webview(
              _controller,
              permissionRequested: (url, kind, isUserInitiated) =>
                  wv_win.WebviewPermissionDecision.allow,
            ),
            if (_loading)
              const Positioned(
                top: 0, left: 0, right: 0,
                child: LinearProgressIndicator(
                    valueColor: AlwaysStoppedAnimation<Color>(Color(0xFFE53935)),
                    backgroundColor: Colors.transparent),
              ),
          ]),
        ),
    ]);
  }
}

// ─── PC版（webview_windows）プレイリスト展開シート ────────────────────────────

class _WindowsPlaylistExtractSheet extends StatefulWidget {
  final List<String> urls;
  final String playlistId;
  final bool extractPageTitle;
  final void Function(List<String> videoIds, List<String> titles,
      String? pageTitle, List<int> viewCounts) onResults;
  const _WindowsPlaylistExtractSheet({
    required this.urls,
    required this.playlistId,
    required this.extractPageTitle,
    required this.onResults,
  });
  @override
  State<_WindowsPlaylistExtractSheet> createState() =>
      _WindowsPlaylistExtractSheetState();
}

class _WindowsPlaylistExtractSheetState
    extends State<_WindowsPlaylistExtractSheet> {
  final wv_win.WebviewController _controller = wv_win.WebviewController();
  bool _initialized = false;
  bool _loading = true;
  bool _finished = false;
  int _urlIndex = 0;
  // 全URLからの累積結果
  final List<String> _allIds = [];
  final List<String> _allTitles = [];
  final List<int> _allViewCounts = [];
  final Set<String> _seenIds = {};
  String? _pageTitle;

  Timer? _pollTimer;
  Timer? _safetyTimer;

  @override
  void initState() {
    super.initState();
    _initController();
    // 万一の無限待ち防止（WebView2側で詰まったときの保険）
    _safetyTimer = Timer(const Duration(seconds: 120), () {
      if (!_finished && mounted) _forceFinish();
    });
  }

  Future<void> _initController() async {
    try {
      await _controller.initialize();
      _controller.loadingState.listen((state) {
        if (!mounted) return;
        setState(() => _loading = state == wv_win.LoadingState.loading);
        if (state == wv_win.LoadingState.navigationCompleted) {
          // 2秒待ってからJS側で全自動スクロール+抽出
          Future.delayed(const Duration(seconds: 2), _extractAll);
        }
      });
      // ページタイトル取得
      _controller.title.listen((t) {
        if (widget.extractPageTitle &&
            t != null &&
            t.isNotEmpty &&
            _pageTitle == null) {
          final clean = t
              .replaceAll(RegExp(r'\s*-\s*YouTube\s*$'), '')
              .replaceAll(RegExp(r'\s*-\s*Shorts\s*$'), '')
              .trim();
          if (clean.isNotEmpty) _pageTitle = clean;
        }
      });
      await _controller.loadUrl(widget.urls[_urlIndex]);
      if (mounted) setState(() => _initialized = true);
    } catch (_) {}
  }

  void _onExtracted(String encoded) {
    if (_finished) return;
    try {
      final parts = encoded.split('|||');
      for (final p in parts) {
        final kv = p.split(':::');
        if (kv.length >= 2 && kv[0].isNotEmpty) {
          if (_seenIds.add(kv[0])) {
            _allIds.add(kv[0]);
            _allTitles.add(kv[1].isEmpty ? 'Video' : kv[1]);
            _allViewCounts
                .add(kv.length >= 3 ? (int.tryParse(kv[2]) ?? -1) : -1);
          }
        }
      }
    } catch (_) {}
    _advanceOrFinish();
  }

  void _advanceOrFinish() {
    if (_finished) return;
    if (_urlIndex + 1 < widget.urls.length) {
      _urlIndex++;
      // 次URLに行く前にJS側のフラグを明示リセット
      _controller.executeScript(
        'window.__MM_PLAYLIST_RESULT__ = null;'
        'window.__MM_PLAYLIST_DONE__ = false;'
        'window.__MM_EXTRACT_RUNNING__ = false;',
      ).catchError((_) => null);
      _controller.loadUrl(widget.urls[_urlIndex]).catchError((_) {});
    } else {
      _forceFinish();
    }
  }

  void _forceFinish() {
    if (_finished) return;
    _finished = true;
    _pollTimer?.cancel();
    _pollTimer = null;
    _safetyTimer?.cancel();
    _safetyTimer = null;
    if (_allIds.isNotEmpty || _pageTitle != null) {
      widget.onResults(_allIds, _allTitles, _pageTitle, _allViewCounts);
    }
    if (mounted) Navigator.pop(context);
  }

  // ── JS 側の抽出完了をポーリングで拾う ────────────────────────────────────
  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(milliseconds: 500),
        (timer) async {
      if (_finished || !mounted) {
        timer.cancel();
        return;
      }
      try {
        final doneRaw = await _controller
            .executeScript('(window.__MM_PLAYLIST_DONE__===true)?1:0');
        if (_numFromJsResult(doneRaw) != 1) return;

        final payloadRaw = await _controller
            .executeScript('window.__MM_PLAYLIST_RESULT__||""');
        final payload = _stringFromJsResult(payloadRaw);

        timer.cancel();
        _pollTimer = null;
        _onExtracted(payload);
      } catch (_) {
        // 次のtickで再試行
      }
    });
  }

  /// webview_windows の executeScript は
  ///  - バージョン/環境によって「素の値」または「JSON 文字列」を返す
  /// どちらでも動くようにパースする
  static String _stringFromJsResult(dynamic r) {
    if (r == null) return '';
    if (r is String) {
      // "abc" のようにダブルクォートで囲まれていたら JSON デコード
      if (r.length >= 2 && r.startsWith('"') && r.endsWith('"')) {
        try {
          final decoded = jsonDecode(r);
          if (decoded is String) return decoded;
        } catch (_) {}
      }
      return r;
    }
    return r.toString();
  }

  static int _numFromJsResult(dynamic r) {
    if (r == null) return 0;
    if (r is num) return r.toInt();
    if (r is bool) return r ? 1 : 0;
    final s = r.toString().trim();
    if (s == 'true') return 1;
    if (s == 'false') return 0;
    return int.tryParse(s) ?? 0;
  }

  Future<void> _extractAll() async {
    if (_finished) return;
    try {
      await _controller.executeScript(r'''
        (function() {
          if (window.__MM_EXTRACT_RUNNING__) return;
          window.__MM_EXTRACT_RUNNING__ = true;
          window.__MM_PLAYLIST_RESULT__ = null;
          window.__MM_PLAYLIST_DONE__ = false;

          function countVideos() {
            var links = document.querySelectorAll('a[href*="/watch?v="], a[href*="/shorts/"]');
            var seen = {};
            var count = 0;
            for (var i = 0; i < links.length; i++) {
              var href = links[i].getAttribute('href') || '';
              if (href.indexOf('list=') !== -1 && href.indexOf('index=') === -1) continue;
              var vid = '';
              var m = href.match(/[?&]v=([a-zA-Z0-9_-]{11})/);
              if (m) vid = m[1];
              else {
                var ms = href.match(/\/shorts\/([a-zA-Z0-9_-]{11})/);
                if (ms) vid = ms[1];
              }
              if (!vid || seen[vid]) continue;
              seen[vid] = true;
              count++;
            }
            return count;
          }

          function scrollAll(cb) {
            var lastCount = 0;
            var stable = 0;
            var attempts = 0;
            var maxAttempts = 80;
            function step() {
              attempts++;
              try {
                var sh = Math.max(
                  document.body.scrollHeight,
                  document.documentElement.scrollHeight
                );
                window.scrollTo(0, sh);
                window.scrollBy(0, 3000);
              } catch(e) {}
              setTimeout(function() {
                var c = countVideos();
                if (c > lastCount) { lastCount = c; stable = 0; }
                else { stable++; }
                if (stable >= 5 || attempts >= maxAttempts) { cb(); return; }
                step();
              }, 700);
            }
            step();
          }

          function extractAll() {
            try {
              var links = document.querySelectorAll('a[href*="/watch?v="], a[href*="/shorts/"]');
              var seen = {};
              var results = [];
              for (var i = 0; i < links.length; i++) {
                var href = links[i].getAttribute('href') || '';
                if (href.indexOf('list=') !== -1 && href.indexOf('index=') === -1) continue;
                var vid = '';
                var m = href.match(/[?&]v=([a-zA-Z0-9_-]{11})/);
                if (m) vid = m[1];
                else {
                  var ms = href.match(/\/shorts\/([a-zA-Z0-9_-]{11})/);
                  if (ms) vid = ms[1];
                }
                if (!vid || seen[vid]) continue;
                seen[vid] = true;
                var title = '';
                var views = '-1';
                try {
                  var p = links[i].closest('ytd-playlist-video-renderer, ytd-compact-video-renderer, ytd-rich-item-renderer, ytd-rich-grid-media, ytd-grid-video-renderer, ytd-video-renderer, ytd-reel-item-renderer, ytm-shorts-lockup-view-model');
                  if (p) {
                    var h3 = p.querySelector('#video-title, #video-title-link, h3, .title');
                    if (h3) title = (h3.textContent || h3.getAttribute('title') || '').trim();
                    var metaEls = p.querySelectorAll('#metadata-line span, #metadata span, .inline-metadata-item, ytd-video-meta-block span, .style-scope.ytd-video-meta-block');
                    for (var j = 0; j < metaEls.length; j++) {
                      var txt = (metaEls[j].textContent || '').trim();
                      var vm = txt.match(/([\d,.]+)\s*(万|億|K|M|B)?\s*(回|views|view)/i);
                      if (vm) {
                        var num = parseFloat(vm[1].replace(/,/g, ''));
                        var unit = (vm[2] || '').toUpperCase();
                        if (unit === '万') num *= 10000;
                        else if (unit === '億') num *= 100000000;
                        else if (unit === 'K') num *= 1000;
                        else if (unit === 'M') num *= 1000000;
                        else if (unit === 'B') num *= 1000000000;
                        views = '' + Math.floor(num);
                        break;
                      }
                    }
                  }
                  if (!title) title = (links[i].getAttribute('aria-label') || links[i].getAttribute('title') || links[i].textContent || '').trim();
                } catch(e) {}
                results.push(vid + ':::' + title.substring(0, 55) + ':::' + views);
              }
              // URLスキームは長文だとWebView2が届けてくれないので、
              // グローバル変数に格納してFlutterからexecuteScriptで取得する
              window.__MM_PLAYLIST_RESULT__ = results.join('|||');
            } catch(e) {
              window.__MM_PLAYLIST_RESULT__ = '';
            } finally {
              window.__MM_PLAYLIST_DONE__ = true;
              window.__MM_EXTRACT_RUNNING__ = false;
            }
          }

          // ページタイトルを document.title に注入（Flutter側の listener が拾う）
          try {
            var nameEl = document.querySelector('ytd-channel-name #text, ytd-c4-tabbed-header-renderer #channel-name, [class*="channel-name"], meta[property="og:title"]');
            var name = '';
            if (nameEl) {
              name = (nameEl.getAttribute('content') || nameEl.textContent || '').trim();
            }
            if (!name) {
              var t = document.title || '';
              name = t.replace(/\s*-\s*YouTube\s*$/, '').replace(/\s*-\s*Shorts\s*$/, '').trim();
            }
            if (name) document.title = name + ' - YouTube';
          } catch(e) {}

          scrollAll(extractAll);
        })();
      ''');
      // JS 側の完了フラグを定期的に確認
      _startPolling();
    } catch (_) {}
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _safetyTimer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final progress = widget.urls.length > 1
        ? ' (${_urlIndex + 1}/${widget.urls.length})'
        : '';
    return Column(children: [
      Container(
        color: const Color(0xFF1A1A2E),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(children: [
          Container(
            width: 24,
            height: 24,
            decoration: const BoxDecoration(
                color: Color(0xFFE53935), shape: BoxShape.circle),
            child: const Icon(Icons.playlist_play_rounded,
                color: Colors.white, size: 16),
          ),
          const SizedBox(width: 8),
          Expanded(
              child: Text('動画を取得中...$progress',
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      fontWeight: FontWeight.bold))),
          if (_loading)
            const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                    strokeWidth: 2,
                    valueColor: AlwaysStoppedAnimation<Color>(
                        Color(0xFFE53935)))),
          IconButton(
            icon: const Icon(Icons.close, color: Colors.white54, size: 20),
            onPressed: _forceFinish, // ← タイマーも確実に止めて閉じる
          ),
        ]),
      ),
      if (!_initialized)
        const Expanded(
          child: Center(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              CircularProgressIndicator(
                  valueColor:
                      AlwaysStoppedAnimation<Color>(Color(0xFFE53935))),
              SizedBox(height: 12),
              Text('WebView2を初期化中...',
                  style: TextStyle(color: Colors.white54, fontSize: 12)),
            ]),
          ),
        )
      else
        Expanded(
          child: Stack(children: [
            wv_win.Webview(
              _controller,
              permissionRequested: (url, kind, isUserInitiated) =>
                  wv_win.WebviewPermissionDecision.allow,
            ),
            if (_loading)
              const Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: LinearProgressIndicator(
                    valueColor:
                        AlwaysStoppedAnimation<Color>(Color(0xFFE53935)),
                    backgroundColor: Colors.transparent),
              ),
          ]),
        ),
    ]);
  }
}

// ─── ユーザー向け問い合わせダイアログ ───────────────────────────────────────────
class _InquiryDialog extends StatefulWidget {
  final MindMapProvider provider;
  const _InquiryDialog({required this.provider});
  @override
  State<_InquiryDialog> createState() => _InquiryDialogState();
}

class _InquiryDialogState extends State<_InquiryDialog> {
  int _tab = 0; // 0=送信フォーム, 1=過去の問い合わせ, 2=開発者専用
  final _msgCtrl = TextEditingController();
  bool _sending = false;
  String? _sentMsgId;
  List<Map<String, dynamic>>? _myInquiries;
  bool _loadingHistory = false;

  // 開発者専用タブ
  final _devPwCtrl = TextEditingController();
  bool _devObscure = true;
  bool _devActivating = false;
  String? _devError;

  // 送信エラーメッセージ
  String? _sendError;

  @override
  void dispose() {
    _msgCtrl.dispose();
    _devPwCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_msgCtrl.text.trim().isEmpty) return;
    setState(() { _sending = true; _sendError = null; });
    try {
      final id = await widget.provider.sendInquiry(_msgCtrl.text);
      if (!mounted) return;
      setState(() {
        _sending = false;
        _sentMsgId = id;
        _msgCtrl.clear();
        _sendError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _sending = false;
        _sendError = 'Firestoreへの送信に失敗しました。\nFirebaseの設定やルールを確認してください。\n詳細: $e';
      });
    }
  }

  Future<void> _loadHistory() async {
    setState(() => _loadingHistory = true);
    try {
      final list = await widget.provider.fetchMyInquiries();
      if (!mounted) return;
      setState(() {
        _myInquiries = list;
        _loadingHistory = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadingHistory = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: const Color(0xFF1E1E2E),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      title: Row(children: [
        const Icon(Icons.email_rounded, color: Color(0xFF4FC3F7), size: 20),
        const SizedBox(width: 8),
        const Text('お問い合わせ',
            style: TextStyle(color: Colors.white, fontSize: 16)),
        const Spacer(),
        IconButton(
          icon: const Icon(Icons.close, color: Colors.white54, size: 18),
          onPressed: () => Navigator.pop(context),
        ),
      ]),
      content: SizedBox(
        width: 380,
        height: 440,
        child: Column(children: [
          // タブ: 開発者モード時はtab1の名前を「お問い合わせ」に変更
          Row(children: [
            _tabBtn('新規送信', 0),
            const SizedBox(width: 6),
            widget.provider.developerMode
                ? _tabBtn('お問い合わせ', 1,
                    icon: Icons.inbox_rounded,
                    color: const Color(0xFFFFB347))
                : _tabBtn('送信履歴', 1),
            const SizedBox(width: 6),
            _tabBtn('開発者専用', 2, icon: Icons.lock_rounded,
                color: const Color(0xFFBA68C8)),
          ]),
          const SizedBox(height: 14),
          Expanded(
            child: _tab == 0
                ? _buildForm()
                : _tab == 1
                    // 開発者モード: 全ユーザー問い合わせ一覧+返信 / 通常: 自分の履歴
                    ? (widget.provider.developerMode
                        ? _buildDevHistory()
                        : _buildHistory())
                    : _buildDevTab(),
          ),
        ]),
      ),
    );
  }

  Widget _tabBtn(String label, int idx,
      {IconData? icon, Color? color}) {
    final selected = _tab == idx;
    final c = color ?? const Color(0xFF4FC3F7);
    return GestureDetector(
      onTap: () {
        setState(() => _tab = idx);
        if (idx == 1 && _myInquiries == null) _loadHistory();
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? c.withValues(alpha: 0.15) : Colors.transparent,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: selected ? c : Colors.white24),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (icon != null) ...[
            Icon(icon, color: selected ? c : Colors.white38, size: 12),
            const SizedBox(width: 4),
          ],
          Text(label,
              style: TextStyle(
                  color: selected ? c : Colors.white54,
                  fontSize: 11,
                  fontWeight: FontWeight.w600)),
        ]),
      ),
    );
  }

  Widget _buildDevTab() {
    final provider = widget.provider;
    final alreadyActive = provider.developerMode;
    if (alreadyActive) {
      return Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Icon(Icons.verified_rounded,
              color: Color(0xFFBA68C8), size: 48),
          const SizedBox(height: 12),
          const Text('開発者モード アクティブ',
              style: TextStyle(
                  color: Color(0xFFBA68C8),
                  fontSize: 16,
                  fontWeight: FontWeight.w700)),
          const SizedBox(height: 6),
          const Text('右上メニューの「クラウド同期」から\n開発者機能にアクセスできます',
              style: TextStyle(color: Colors.white54, fontSize: 12),
              textAlign: TextAlign.center),
          const SizedBox(height: 20),
          OutlinedButton(
            style: OutlinedButton.styleFrom(
                side: const BorderSide(color: Colors.redAccent)),
            onPressed: () {
              provider.deactivateDeveloperMode();
              setState(() {});
            },
            child: const Text('無効化',
                style: TextStyle(color: Colors.redAccent)),
          ),
        ]),
      );
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Container(
        width: double.infinity,
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: const Color(0xFFBA68C8).withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
              color: const Color(0xFFBA68C8).withValues(alpha: 0.3)),
        ),
        child: const Row(children: [
          Icon(Icons.info_outline_rounded,
              color: Color(0xFFBA68C8), size: 14),
          SizedBox(width: 6),
          Expanded(
            child: Text('このエリアはアプリの開発者専用です。\n正しいパスワードを入力すると管理機能が有効になります。',
                style: TextStyle(
                    color: Color(0xFFBA68C8), fontSize: 11)),
          ),
        ]),
      ),
      const SizedBox(height: 16),
      const Text('パスワード',
          style: TextStyle(color: Colors.white54, fontSize: 12)),
      const SizedBox(height: 6),
      StatefulBuilder(
        builder: (ctx, setSt) => TextField(
          controller: _devPwCtrl,
          obscureText: _devObscure,
          style: const TextStyle(color: Colors.white, fontSize: 13),
          decoration: InputDecoration(
            hintText: '開発者パスワードを入力',
            hintStyle: const TextStyle(color: Colors.white24, fontSize: 12),
            filled: true,
            fillColor: Colors.white.withValues(alpha: 0.05),
            border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: BorderSide.none),
            contentPadding: const EdgeInsets.symmetric(
                horizontal: 12, vertical: 10),
            errorText: _devError,
            errorStyle:
                const TextStyle(color: Colors.redAccent, fontSize: 11),
            suffixIcon: IconButton(
              icon: Icon(
                  _devObscure ? Icons.visibility_off : Icons.visibility,
                  color: Colors.white38, size: 18),
              onPressed: () =>
                  setState(() => _devObscure = !_devObscure),
            ),
          ),
          onSubmitted: (_) => _activateDev(ctx, provider),
        ),
      ),
      const SizedBox(height: 12),
      SizedBox(
        width: double.infinity,
        child: ElevatedButton.icon(
          style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFBA68C8),
              padding: const EdgeInsets.symmetric(vertical: 11)),
          icon: _devActivating
              ? const SizedBox(
                  width: 14, height: 14,
                  child: CircularProgressIndicator(
                      strokeWidth: 2, color: Colors.white))
              : const Icon(Icons.lock_open_rounded,
                  size: 16, color: Colors.white),
          label: Text(
              _devActivating ? '認証中...' : '開発者モードを有効化',
              style: const TextStyle(color: Colors.white)),
          onPressed: _devActivating
              ? null
              : () => _activateDev(context, provider),
        ),
      ),
    ]);
  }

  Future<void> _activateDev(
      BuildContext ctx, MindMapProvider provider) async {
    setState(() {
      _devActivating = true;
      _devError = null;
    });
    final ok = await provider.activateDeveloperMode(_devPwCtrl.text);
    if (!mounted) return;
    setState(() => _devActivating = false);
    if (ok) {
      _devPwCtrl.clear();
      // 成功: 同じタブを再描画
      setState(() {});
      ScaffoldMessenger.of(ctx).showSnackBar(
        const SnackBar(
            content: Text('開発者モードが有効になりました'),
            backgroundColor: Color(0xFFBA68C8),
            duration: Duration(seconds: 2)),
      );
    } else {
      setState(() => _devError = 'パスワードが違います');
    }
  }

  Widget _buildForm() {
    if (_sentMsgId != null) {
      return Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Icon(Icons.check_circle_rounded,
              color: Color(0xFF43B97F), size: 48),
          const SizedBox(height: 12),
          const Text('送信しました！',
              style: TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          const Text('返信は「送信履歴」タブで確認できます',
              style: TextStyle(color: Colors.white54, fontSize: 12),
              textAlign: TextAlign.center),
          const SizedBox(height: 20),
          TextButton(
            onPressed: () => setState(() => _sentMsgId = null),
            child: const Text('続けて送信する',
                style: TextStyle(color: Color(0xFF4FC3F7))),
          ),
        ]),
      );
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Text('メッセージ',
          style: TextStyle(color: Colors.white54, fontSize: 12)),
      const SizedBox(height: 6),
      Expanded(
        child: TextField(
          controller: _msgCtrl,
          maxLines: null,
          expands: true,
          style: const TextStyle(color: Colors.white, fontSize: 13),
          textAlignVertical: TextAlignVertical.top,
          decoration: InputDecoration(
            hintText: 'ご意見・ご要望・バグ報告などをお書きください',
            hintStyle: const TextStyle(color: Colors.white24, fontSize: 12),
            filled: true,
            fillColor: Colors.white.withValues(alpha: 0.05),
            border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: BorderSide.none),
            contentPadding: const EdgeInsets.all(12),
          ),
        ),
      ),
      const SizedBox(height: 12),
      if (_sendError != null)
        Container(
          width: double.infinity,
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: Colors.redAccent.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: Colors.redAccent.withValues(alpha: 0.4)),
          ),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Icon(Icons.error_outline_rounded,
                color: Colors.redAccent, size: 14),
            const SizedBox(width: 6),
            Expanded(
              child: Text(_sendError!,
                  style: const TextStyle(
                      color: Colors.redAccent, fontSize: 11)),
            ),
          ]),
        ),
      SizedBox(
        width: double.infinity,
        child: ElevatedButton.icon(
          style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF4FC3F7),
              padding: const EdgeInsets.symmetric(vertical: 12)),
          icon: _sending
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                      strokeWidth: 2, color: Colors.black87))
              : const Icon(Icons.send_rounded,
                  size: 16, color: Colors.black87),
          label: Text(_sending ? '送信中...' : '送信する',
              style: const TextStyle(
                  color: Colors.black87, fontWeight: FontWeight.w700)),
          onPressed: _sending ? null : _submit,
        ),
      ),
    ]);
  }

  // 開発者モード用: 全ユーザーの問い合わせ一覧 + 返信機能（インライン）
  Widget _buildDevHistory() {
    return _DevHistoryInlineView(provider: widget.provider);
  }

  Widget _buildHistory() {
    if (_loadingHistory) {
      return const Center(
          child: CircularProgressIndicator(color: Color(0xFF4FC3F7)));
    }
    if (_myInquiries == null || _myInquiries!.isEmpty) {
      return const Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.inbox_rounded, color: Colors.white24, size: 40),
          SizedBox(height: 8),
          Text('送信履歴はありません',
              style: TextStyle(color: Colors.white38, fontSize: 13)),
        ]),
      );
    }
    return ListView.builder(
      itemCount: _myInquiries!.length,
      itemBuilder: (_, i) {
        final inq = _myInquiries![i];
        final ts = inq['timestamp'] as String? ?? '';
        final dt = DateTime.tryParse(ts)?.toLocal();
        final dtStr = dt != null
            ? '${dt.year}/${dt.month.toString().padLeft(2, '0')}/${dt.day.toString().padLeft(2, '0')} ${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}'
            : '';
        final reply = inq['reply'] as String? ?? '';
        final hasReply = reply.isNotEmpty;
        final replyTs = inq['replyTimestamp'] as String? ?? '';
        final replyDt = DateTime.tryParse(replyTs)?.toLocal();
        final replyDtStr = replyDt != null
            ? '${replyDt.year}/${replyDt.month.toString().padLeft(2, '0')}/${replyDt.day.toString().padLeft(2, '0')} ${replyDt.hour.toString().padLeft(2, '0')}:${replyDt.minute.toString().padLeft(2, '0')}'
            : '';

        return Container(
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.05),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
                color: hasReply
                    ? const Color(0xFF43B97F).withValues(alpha: 0.4)
                    : Colors.white.withValues(alpha: 0.08)),
          ),
          child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
            Row(children: [
              Icon(Icons.chat_bubble_outline_rounded,
                  color: Colors.white38, size: 14),
              const SizedBox(width: 6),
              Text('送信: $dtStr',
                  style: const TextStyle(
                      color: Colors.white38, fontSize: 11)),
              const Spacer(),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: hasReply
                      ? const Color(0xFF43B97F).withValues(alpha: 0.2)
                      : Colors.white.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  hasReply ? '返信あり' : '未返信',
                  style: TextStyle(
                      color: hasReply
                          ? const Color(0xFF43B97F)
                          : Colors.white38,
                      fontSize: 10,
                      fontWeight: FontWeight.w600),
                ),
              ),
            ]),
            const SizedBox(height: 6),
            Text(inq['message'] as String? ?? '',
                style:
                    const TextStyle(color: Colors.white, fontSize: 13)),
            if (hasReply) ...[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFF43B97F).withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                      color: const Color(0xFF43B97F)
                          .withValues(alpha: 0.3)),
                ),
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                  Row(children: [
                    const Icon(Icons.reply_rounded,
                        color: Color(0xFF43B97F), size: 14),
                    const SizedBox(width: 4),
                    Text('開発者からの返信 ($replyDtStr)',
                        style: const TextStyle(
                            color: Color(0xFF43B97F),
                            fontSize: 11,
                            fontWeight: FontWeight.w600)),
                  ]),
                  const SizedBox(height: 4),
                  Text(reply,
                      style: const TextStyle(
                          color: Colors.white, fontSize: 13)),
                ]),
              ),
            ],
            // ── 削除ボタン ──
            const SizedBox(height: 4),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 8, vertical: 4),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                icon: const Icon(Icons.delete_outline_rounded,
                    color: Colors.white24, size: 13),
                label: const Text('削除',
                    style: TextStyle(
                        color: Colors.white24, fontSize: 11)),
                onPressed: () async {
                  final msgId = inq['id'] as String;
                  final ok = await widget.provider.deleteMyInquiry(msgId);
                  if (!mounted) return;
                  if (ok) {
                    setState(() => _myInquiries!.removeAt(i));
                  }
                },
              ),
            ),
          ]),
        );
      },
    );
  }
}

// ─── 開発者向け受信箱ダイアログ ────────────────────────────────────────────────
class _DevInboxDialog extends StatefulWidget {
  final MindMapProvider provider;
  const _DevInboxDialog({required this.provider});
  @override
  State<_DevInboxDialog> createState() => _DevInboxDialogState();
}

class _DevInboxDialogState extends State<_DevInboxDialog> {
  List<Map<String, dynamic>>? _inquiries;
  bool _loading = true;
  String? _error;
  String? _replyingId;
  final _replyCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _replyCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() { _loading = true; _error = null; });
    try {
      final list = await widget.provider.fetchAllInquiries();
      if (!mounted) return;
      setState(() { _inquiries = list; _loading = false; });
    } catch (e) {
      if (!mounted) return;
      setState(() { _error = e.toString(); _loading = false; });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: const Color(0xFF0D0D1A),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      title: Row(children: [
        const Icon(Icons.inbox_rounded, color: Color(0xFFFFB347), size: 20),
        const SizedBox(width: 8),
        Text(
          '受信箱 ${_inquiries != null ? "(${_inquiries!.length}件)" : ""}',
          style: const TextStyle(color: Colors.white, fontSize: 16),
        ),
        const Spacer(),
        IconButton(
          icon: const Icon(Icons.refresh_rounded,
              color: Colors.white54, size: 18),
          onPressed: _load,
          tooltip: '更新',
        ),
        IconButton(
          icon: const Icon(Icons.close, color: Colors.white54, size: 18),
          onPressed: () => Navigator.pop(context),
        ),
      ]),
      content: SizedBox(
        width: 500,
        height: 560,
        child: _loading
            ? const Center(
                child: CircularProgressIndicator(
                    color: Color(0xFFFFB347)))
            : _error != null
                ? Center(
                    child: Text(_error!,
                        style: const TextStyle(
                            color: Colors.redAccent, fontSize: 12)))
                : _inquiries == null || _inquiries!.isEmpty
                    ? const Center(
                        child: Column(mainAxisSize: MainAxisSize.min, children: [
                          Icon(Icons.inbox_rounded,
                              color: Colors.white24, size: 48),
                          SizedBox(height: 10),
                          Text('問い合わせはまだありません',
                              style: TextStyle(
                                  color: Colors.white38, fontSize: 14)),
                        ]))
                    : ListView.builder(
                        itemCount: _inquiries!.length,
                        itemBuilder: (_, i) => _buildItem(i),
                      ),
      ),
    );
  }

  Widget _buildItem(int i) {
    final inq = _inquiries![i];
    final msgId = inq['id'] as String;
    final ts = inq['timestamp'] as String? ?? '';
    final dt = DateTime.tryParse(ts)?.toLocal();
    final dtStr = dt != null
        ? '${dt.year}/${dt.month.toString().padLeft(2, '0')}/${dt.day.toString().padLeft(2, '0')} ${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}'
        : '';
    final reply = inq['reply'] as String? ?? '';
    final hasReply = reply.isNotEmpty;
    final status = inq['status'] as String? ?? 'open';
    final isReplying = _replyingId == msgId;
    final uid = inq['uid'] as String? ?? '';

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
            color: hasReply
                ? const Color(0xFF43B97F).withValues(alpha: 0.3)
                : Colors.white.withValues(alpha: 0.08)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        // ヘッダー
        Row(children: [
          Icon(Icons.person_rounded, color: Colors.white38, size: 14),
          const SizedBox(width: 4),
          Expanded(
            child: Text(uid.length > 12
                ? '${uid.substring(0, 8)}...'
                : uid,
                style: const TextStyle(
                    color: Colors.white38,
                    fontSize: 11,
                    fontFamily: 'monospace')),
          ),
          Text(dtStr,
              style:
                  const TextStyle(color: Colors.white24, fontSize: 10)),
          const SizedBox(width: 8),
          Container(
            padding:
                const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: hasReply
                  ? const Color(0xFF43B97F).withValues(alpha: 0.2)
                  : const Color(0xFFFFB347).withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              status == 'replied' ? '返信済' : '未返信',
              style: TextStyle(
                  color: status == 'replied'
                      ? const Color(0xFF43B97F)
                      : const Color(0xFFFFB347),
                  fontSize: 10,
                  fontWeight: FontWeight.w700),
            ),
          ),
        ]),
        const SizedBox(height: 8),

        // メッセージ本文
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.04),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(inq['message'] as String? ?? '',
              style: const TextStyle(color: Colors.white, fontSize: 13)),
        ),

        // 既存の返信
        if (hasReply) ...[
          const SizedBox(height: 8),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: const Color(0xFF43B97F).withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                  color: const Color(0xFF43B97F).withValues(alpha: 0.3)),
            ),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
              const Row(children: [
                Icon(Icons.reply_rounded,
                    color: Color(0xFF43B97F), size: 14),
                SizedBox(width: 4),
                Text('あなたの返信',
                    style: TextStyle(
                        color: Color(0xFF43B97F),
                        fontSize: 11,
                        fontWeight: FontWeight.w600)),
              ]),
              const SizedBox(height: 4),
              Text(reply,
                  style: const TextStyle(
                      color: Colors.white, fontSize: 13)),
            ]),
          ),
        ],

        // 返信フォーム（開閉式）
        if (isReplying) ...[
          const SizedBox(height: 10),
          TextField(
            controller: _replyCtrl,
            maxLines: 3,
            autofocus: true,
            style: const TextStyle(color: Colors.white, fontSize: 13),
            decoration: InputDecoration(
              hintText: '返信メッセージを入力',
              hintStyle: const TextStyle(
                  color: Colors.white24, fontSize: 12),
              filled: true,
              fillColor: Colors.white.withValues(alpha: 0.05),
              border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: BorderSide.none),
              contentPadding: const EdgeInsets.all(10),
            ),
          ),
          const SizedBox(height: 8),
          Row(children: [
            TextButton(
              onPressed: () => setState(() {
                _replyingId = null;
                _replyCtrl.clear();
              }),
              child: const Text('キャンセル',
                  style: TextStyle(color: Colors.white38)),
            ),
            const Spacer(),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF43B97F),
                  padding: const EdgeInsets.symmetric(
                      horizontal: 16, vertical: 8)),
              icon: const Icon(Icons.send_rounded,
                  size: 14, color: Colors.white),
              label: const Text('返信を送る',
                  style: TextStyle(color: Colors.white)),
              onPressed: () async {
                if (_replyCtrl.text.trim().isEmpty) return;
                final ok = await widget.provider.replyToInquiry(
                    msgId, _replyCtrl.text);
                if (!mounted) return;
                if (ok) {
                  setState(() {
                    _inquiries![i]['reply'] = _replyCtrl.text;
                    _inquiries![i]['status'] = 'replied';
                    _replyingId = null;
                  });
                  _replyCtrl.clear();
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                        content: Text('返信を送りました'),
                        backgroundColor: Color(0xFF43B97F)),
                  );
                } else {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                        content: Text('返信に失敗しました'),
                        backgroundColor: Colors.redAccent),
                  );
                }
              },
            ),
          ]),
        ] else ...[
          const SizedBox(height: 8),
          Row(children: [
            TextButton.icon(
              style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 10, vertical: 6)),
              icon: const Icon(Icons.reply_rounded,
                  size: 14, color: Color(0xFF4FC3F7)),
              label: Text(
                  hasReply ? '返信を編集' : '返信する',
                  style: const TextStyle(
                      color: Color(0xFF4FC3F7), fontSize: 12)),
              onPressed: () => setState(() {
                _replyingId = msgId;
                _replyCtrl.text = reply;
              }),
            ),
            const Spacer(),
            IconButton(
              icon: const Icon(Icons.delete_rounded,
                  color: Colors.white24, size: 16),
              tooltip: '削除',
              onPressed: () async {
                final ok = await widget.provider.deleteInquiry(msgId);
                if (!mounted) return;
                if (ok) {
                  setState(() => _inquiries!.removeAt(i));
                }
              },
            ),
          ]),
        ],
      ]),
    );
  }
}

// ─── 複数ノード一括編集シート ──────────────────────────────────────────────────
class _BulkEditSheet extends StatefulWidget {
  final Set<String> selectedIds;
  final MindMapProvider provider;
  final VoidCallback onClose;
  const _BulkEditSheet({
    required this.selectedIds,
    required this.provider,
    required this.onClose,
  });
  @override
  State<_BulkEditSheet> createState() => _BulkEditSheetState();
}

class _BulkEditSheetState extends State<_BulkEditSheet> {
  // 選択された色 (null=変更しない)
  Color? _selectedColor;
  double _width = 160.0;
  double _height = 42.0;
  double _titleFontSize = 15.0;
  bool _widthChanged = false;
  bool _heightChanged = false;
  bool _fontChanged = false;

  // AI処理状態
  bool _aiRunning = false;
  String _aiStatus = '';
  int _aiProgress = 0;
  int _aiTotal = 0;

  static const _colorOptions = [
    Color(0xFF6C63FF), Color(0xFF43B97F), Color(0xFFFF6B6B),
    Color(0xFFFFB347), Color(0xFF4FC3F7), Color(0xFFBA68C8),
    Color(0xFF90CAF9), Color(0xFFE6EE9C), Color(0xFFFFAB91),
    Color(0xFF80CBC4), Color(0xFFF48FB1), Color(0xFFCE93D8),
  ];

  void _applyColor() {
    if (_selectedColor == null) return;
    for (final id in widget.selectedIds) {
      widget.provider.updateNodeColor(id, _selectedColor!);
    }
    setState(() {});
  }

  void _applySize() {
    for (final id in widget.selectedIds) {
      final node = widget.provider.currentPage.nodes[id];
      if (node == null) continue;
      widget.provider.updateNodeSize(
        id,
        _widthChanged ? _width : node.width,
        _heightChanged ? _height : node.height,
      );
    }
  }

  void _applyFont() {
    for (final id in widget.selectedIds) {
      widget.provider.updateNodeTitleFontSize(id, _titleFontSize);
    }
  }

  Future<void> _runAiBulk(String mode) async {
    if (!widget.provider.hasGeminiKey) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('Gemini APIキーを設定してください'),
            backgroundColor: Colors.redAccent),
      );
      return;
    }
    final ids = widget.selectedIds.toList();
    setState(() {
      _aiRunning = true;
      _aiTotal = ids.length;
      _aiProgress = 0;
      _aiStatus = '';
    });
    for (int i = 0; i < ids.length; i++) {
      final id = ids[i];
      final node = widget.provider.currentPage.nodes[id];
      if (node == null) continue;
      setState(() {
        _aiProgress = i + 1;
        _aiStatus =
            '${node.title.length > 12 ? "${node.title.substring(0, 10)}..." : node.title} を処理中 ($_aiProgress/$_aiTotal)';
      });
      try {
        if (mode == 'explain') {
          await widget.provider.aiExplainNode(id);
        } else if (mode == 'children') {
          await widget.provider.aiGenerateChildren(id);
        }
      } catch (e) {
        // 1件失敗しても続行
        debugPrint('AI bulk error ($id): $e');
      }
    }
    if (!mounted) return;
    setState(() {
      _aiRunning = false;
      _aiStatus = '完了！ ($_aiTotal/${_aiTotal}件処理)';
    });
    await Future.delayed(const Duration(seconds: 2));
    if (mounted) setState(() => _aiStatus = '');
  }

  @override
  Widget build(BuildContext context) {
    final count = widget.selectedIds.length;
    return Container(
      decoration: const BoxDecoration(
        color: Color(0xFF1A1A2E),
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        border: Border(
            top: BorderSide(color: Color(0xFF6C63FF), width: 2)),
      ),
      child: SafeArea(
        child: Padding(
          padding: EdgeInsets.only(
            left: 20, right: 20, top: 16,
            bottom: MediaQuery.of(context).viewInsets.bottom + 16,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // ── ヘッダー ──
                Row(children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: const Color(0xFF6C63FF).withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                          color: const Color(0xFF6C63FF)
                              .withValues(alpha: 0.6)),
                    ),
                    child: Text('$count 個のノードを選択中',
                        style: const TextStyle(
                            color: Color(0xFF6C63FF),
                            fontSize: 12,
                            fontWeight: FontWeight.w700)),
                  ),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.close,
                        color: Colors.white54, size: 20),
                    onPressed: () {
                      Navigator.pop(context);
                      widget.onClose();
                    },
                  ),
                ]),

                const Divider(color: Colors.white12, height: 20),

                // ── 色変更 ──
                _sectionTitle(Icons.palette_rounded, '色を一括変更',
                    const Color(0xFFBA68C8)),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: _colorOptions.map((c) {
                    final selected = _selectedColor == c;
                    return GestureDetector(
                      onTap: () {
                        setState(() => _selectedColor = c);
                        _applyColor();
                      },
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 150),
                        width: selected ? 36 : 30,
                        height: selected ? 36 : 30,
                        decoration: BoxDecoration(
                          color: c,
                          shape: BoxShape.circle,
                          border: Border.all(
                              color: selected
                                  ? Colors.white
                                  : Colors.transparent,
                              width: 2.5),
                          boxShadow: selected
                              ? [BoxShadow(color: c.withValues(alpha: 0.7),
                                  blurRadius: 8)]
                              : null,
                        ),
                      ),
                    );
                  }).toList(),
                ),

                const SizedBox(height: 16),

                // ── サイズ変更 ──
                _sectionTitle(Icons.aspect_ratio_rounded, 'サイズを一括変更',
                    const Color(0xFF4FC3F7)),
                const SizedBox(height: 8),
                Row(children: [
                  const Text('幅', style: TextStyle(
                      color: Colors.white54, fontSize: 12)),
                  Expanded(
                    child: Slider(
                      value: _width.clamp(80, 300),
                      min: 80, max: 300,
                      divisions: 22,
                      activeColor: const Color(0xFF4FC3F7),
                      inactiveColor: Colors.white12,
                      label: _width.round().toString(),
                      onChanged: (v) =>
                          setState(() { _width = v; _widthChanged = true; }),
                      onChangeEnd: (_) => _applySize(),
                    ),
                  ),
                  SizedBox(
                    width: 36,
                    child: Text('${_width.round()}',
                        style: const TextStyle(
                            color: Colors.white54, fontSize: 12),
                        textAlign: TextAlign.right),
                  ),
                ]),
                Row(children: [
                  const Text('高さ', style: TextStyle(
                      color: Colors.white54, fontSize: 12)),
                  Expanded(
                    child: Slider(
                      value: _height.clamp(36, 200),
                      min: 36, max: 200,
                      divisions: 20,
                      activeColor: const Color(0xFF4FC3F7),
                      inactiveColor: Colors.white12,
                      label: _height.round().toString(),
                      onChanged: (v) =>
                          setState(() { _height = v; _heightChanged = true; }),
                      onChangeEnd: (_) => _applySize(),
                    ),
                  ),
                  SizedBox(
                    width: 36,
                    child: Text('${_height.round()}',
                        style: const TextStyle(
                            color: Colors.white54, fontSize: 12),
                        textAlign: TextAlign.right),
                  ),
                ]),
                Row(children: [
                  const Text('フォント', style: TextStyle(
                      color: Colors.white54, fontSize: 12)),
                  Expanded(
                    child: Slider(
                      value: _titleFontSize.clamp(8, 28),
                      min: 8, max: 28,
                      divisions: 20,
                      activeColor: const Color(0xFF4FC3F7),
                      inactiveColor: Colors.white12,
                      label: _titleFontSize.round().toString(),
                      onChanged: (v) =>
                          setState(() { _titleFontSize = v; _fontChanged = true; }),
                      onChangeEnd: (_) { if (_fontChanged) _applyFont(); },
                    ),
                  ),
                  SizedBox(
                    width: 36,
                    child: Text('${_titleFontSize.round()}pt',
                        style: const TextStyle(
                            color: Colors.white54, fontSize: 12),
                        textAlign: TextAlign.right),
                  ),
                ]),

                const Divider(color: Colors.white12, height: 20),

                // ── AI 一括適用 ──
                _sectionTitle(Icons.auto_awesome_rounded, 'AI機能を一括適用',
                    const Color(0xFFFFB347)),
                const SizedBox(height: 4),
                if (!widget.provider.hasGeminiKey)
                  const Padding(
                    padding: EdgeInsets.only(bottom: 8),
                    child: Text('※ AIを使うにはGemini APIキーの設定が必要です',
                        style: TextStyle(
                            color: Colors.orangeAccent, fontSize: 11)),
                  ),

                if (_aiRunning) ...[
                  const SizedBox(height: 4),
                  LinearProgressIndicator(
                    value: _aiTotal > 0 ? _aiProgress / _aiTotal : null,
                    backgroundColor: Colors.white12,
                    valueColor: const AlwaysStoppedAnimation<Color>(
                        Color(0xFFFFB347)),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  const SizedBox(height: 6),
                  Text(_aiStatus,
                      style: const TextStyle(
                          color: Colors.white54, fontSize: 11)),
                  const SizedBox(height: 8),
                ] else if (_aiStatus.isNotEmpty) ...[
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Row(children: [
                      const Icon(Icons.check_circle_rounded,
                          color: Color(0xFF43B97F), size: 14),
                      const SizedBox(width: 6),
                      Text(_aiStatus,
                          style: const TextStyle(
                              color: Color(0xFF43B97F), fontSize: 12)),
                    ]),
                  ),
                ],

                Row(children: [
                  Expanded(
                    child: _aiActionBtn(
                      icon: Icons.lightbulb_outline_rounded,
                      label: '用語説明を生成',
                      sub: '各ノードの説明を子ノードとして追加',
                      color: const Color(0xFF4FC3F7),
                      enabled: !_aiRunning && widget.provider.hasGeminiKey,
                      onTap: () => _runAiBulk('explain'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _aiActionBtn(
                      icon: Icons.account_tree_rounded,
                      label: '子ノードを生成',
                      sub: '各ノードの構成要素を子ノードとして展開',
                      color: const Color(0xFFBA68C8),
                      enabled: !_aiRunning && widget.provider.hasGeminiKey,
                      onTap: () => _runAiBulk('children'),
                    ),
                  ),
                ]),
                const SizedBox(height: 4),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _sectionTitle(IconData icon, String label, Color color) {
    return Row(children: [
      Icon(icon, color: color, size: 15),
      const SizedBox(width: 6),
      Text(label,
          style: TextStyle(
              color: color,
              fontSize: 13,
              fontWeight: FontWeight.w700)),
    ]);
  }

  Widget _aiActionBtn({
    required IconData icon,
    required String label,
    required String sub,
    required Color color,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: enabled ? onTap : null,
      child: AnimatedOpacity(
        opacity: enabled ? 1.0 : 0.4,
        duration: const Duration(milliseconds: 200),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: color.withValues(alpha: 0.4)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Icon(icon, color: color, size: 16),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(label,
                      style: TextStyle(
                          color: color,
                          fontSize: 12,
                          fontWeight: FontWeight.w700)),
                ),
              ]),
              const SizedBox(height: 4),
              Text(sub,
                  style: const TextStyle(
                      color: Colors.white38, fontSize: 10)),
            ],
          ),
        ),
      ),
    );
  }
}

// ─── AI一括適用シート ───────────────────────────────────────────────────────
class _BulkAISheet extends StatefulWidget {
  final Set<String> selectedIds;
  final MindMapProvider provider;
  const _BulkAISheet({required this.selectedIds, required this.provider});
  @override
  State<_BulkAISheet> createState() => _BulkAISheetState();
}

class _BulkAISheetState extends State<_BulkAISheet> {
  bool _running = false;
  String _status = '';
  int _progress = 0;
  int _total = 0;
  bool _done = false;

  Future<void> _run(String mode) async {
    if (!widget.provider.hasGeminiKey) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Gemini APIキーを設定してください（右上メニュー → AI設定）'),
          backgroundColor: Colors.redAccent,
          duration: Duration(seconds: 3),
        ),
      );
      return;
    }
    final ids = widget.selectedIds.toList();
    setState(() {
      _running = true;
      _total = ids.length;
      _progress = 0;
      _status = '準備中...';
      _done = false;
    });
    int succeeded = 0;
    for (int i = 0; i < ids.length; i++) {
      final id = ids[i];
      final node = widget.provider.currentPage.nodes[id];
      if (node == null) continue;
      final title = node.title.length > 15
          ? '${node.title.substring(0, 13)}...'
          : node.title;
      setState(() {
        _progress = i + 1;
        _status = '「$title」を処理中 ($_progress/$_total)';
      });
      try {
        if (mode == 'explain') {
          await widget.provider.aiExplainNode(id);
        } else {
          await widget.provider.aiGenerateChildren(id);
        }
        succeeded++;
      } catch (e) {
        debugPrint('AI bulk error: $e');
      }
    }
    if (!mounted) return;
    setState(() {
      _running = false;
      _done = true;
      _status = '完了 ($succeeded/${ids.length}件)';
    });
  }

  @override
  Widget build(BuildContext context) {
    final count = widget.selectedIds.length;
    final hasKey = widget.provider.hasGeminiKey;
    return Container(
      decoration: const BoxDecoration(
        color: Color(0xFF1A1A2E),
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        border: Border(top: BorderSide(color: Color(0xFFFFB347), width: 2)),
      ),
      child: SafeArea(
        child: Padding(
          padding: EdgeInsets.only(
            left: 20, right: 20, top: 16,
            bottom: MediaQuery.of(context).viewInsets.bottom + 20,
          ),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            // ヘッダー
            Row(children: [
              const Icon(Icons.auto_awesome_rounded,
                  color: Color(0xFFFFB347), size: 20),
              const SizedBox(width: 8),
              Text('AI一括適用 — $count 個のノード',
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 15,
                      fontWeight: FontWeight.w700)),
              const Spacer(),
              if (!_running)
                IconButton(
                  icon: const Icon(Icons.close, color: Colors.white54, size: 20),
                  onPressed: () => Navigator.pop(context),
                ),
            ]),

            if (!hasKey) ...[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.orangeAccent.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.orangeAccent.withValues(alpha: 0.4)),
                ),
                child: const Row(children: [
                  Icon(Icons.warning_amber_rounded,
                      color: Colors.orangeAccent, size: 16),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text('Gemini APIキーが未設定です。\n右上メニュー → AI設定 から設定してください。',
                        style: TextStyle(
                            color: Colors.orangeAccent, fontSize: 12)),
                  ),
                ]),
              ),
            ],

            const SizedBox(height: 16),
            const Divider(color: Colors.white12, height: 1),
            const SizedBox(height: 16),

            if (_running) ...[
              LinearProgressIndicator(
                value: _total > 0 ? _progress / _total : null,
                backgroundColor: Colors.white12,
                valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFFFFB347)),
                borderRadius: BorderRadius.circular(4),
                minHeight: 6,
              ),
              const SizedBox(height: 10),
              Text(_status,
                  style: const TextStyle(color: Colors.white70, fontSize: 13)),
              const SizedBox(height: 16),
            ] else if (_done) ...[
              Row(children: [
                const Icon(Icons.check_circle_rounded,
                    color: Color(0xFF43B97F), size: 18),
                const SizedBox(width: 8),
                Text(_status,
                    style: const TextStyle(
                        color: Color(0xFF43B97F),
                        fontSize: 14,
                        fontWeight: FontWeight.w600)),
              ]),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('閉じる',
                      style: TextStyle(color: Colors.white54)),
                ),
              ),
            ] else ...[
              // ── 用語説明 ──
              _aiCard(
                icon: Icons.lightbulb_rounded,
                color: const Color(0xFF4FC3F7),
                title: '用語説明を一括生成',
                description: '選択した各ノードのタイトルについて、AIが説明文を作成して子ノードとして追加します。',
                example: '例) 「機械学習」→ 説明ノードが右側に展開',
                enabled: hasKey,
                onTap: () => _run('explain'),
              ),
              const SizedBox(height: 12),
              // ── 子ノード生成 ──
              _aiCard(
                icon: Icons.account_tree_rounded,
                color: const Color(0xFFBA68C8),
                title: '子ノードを一括生成',
                description: '選択した各ノードの構成要素・関連項目をAIが列挙して子ノードとして展開します。',
                example: '例) 「日本の城」→「姫路城」「松本城」... が子ノードに',
                enabled: hasKey,
                onTap: () => _run('children'),
              ),
              const SizedBox(height: 8),
            ],
          ]),
        ),
      ),
    );
  }

  Widget _aiCard({
    required IconData icon,
    required Color color,
    required String title,
    required String description,
    required String example,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: enabled ? onTap : null,
      child: AnimatedOpacity(
        opacity: enabled ? 1.0 : 0.45,
        duration: const Duration(milliseconds: 150),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.07),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: color.withValues(alpha: 0.45)),
          ),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(icon, color: color, size: 22),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                Text(title,
                    style: TextStyle(
                        color: color,
                        fontSize: 14,
                        fontWeight: FontWeight.w700)),
                const SizedBox(height: 4),
                Text(description,
                    style: const TextStyle(
                        color: Colors.white70, fontSize: 12)),
                const SizedBox(height: 4),
                Text(example,
                    style: TextStyle(
                        color: Colors.white38,
                        fontSize: 11,
                        fontStyle: FontStyle.italic)),
              ]),
            ),
            const SizedBox(width: 8),
            Icon(Icons.arrow_forward_ios_rounded,
                color: color.withValues(alpha: 0.6), size: 14),
          ]),
        ),
      ),
    );
  }
}

// ─── 複数ノード選択アクションオーバーレイ ─────────────────────────────────────
class _MultiNodeActionOverlay extends StatelessWidget {
  final Offset screenPos;
  final int count;
  final VoidCallback onClose;
  final VoidCallback onBulkEdit;
  final VoidCallback onBulkAI;
  final VoidCallback onDelete;
  final VoidCallback onCopy;
  final VoidCallback onGroup;
  final VoidCallback? onAlign;

  const _MultiNodeActionOverlay({
    required this.screenPos,
    required this.count,
    required this.onClose,
    required this.onBulkEdit,
    required this.onBulkAI,
    required this.onDelete,
    required this.onCopy,
    required this.onGroup,
    this.onAlign,
  });

  @override
  Widget build(BuildContext context) {
    const btnSize = 46.0;
    final buttons = [
      _Btn(
        icon: Icons.tune_rounded,
        label: '一括編集',
        color: const Color(0xFF4FC3F7),
        size: btnSize,
        onTap: onBulkEdit,
      ),
      _Btn(
        icon: Icons.auto_awesome_rounded,
        label: 'AI一括',
        color: const Color(0xFFFFB347),
        size: btnSize,
        onTap: onBulkAI,
      ),
      _Btn(
        icon: Icons.content_copy_rounded,
        label: 'コピー',
        color: const Color(0xFF43B97F),
        size: btnSize,
        onTap: onCopy,
      ),
      _Btn(
        icon: Icons.bookmark_add_rounded,
        label: 'グループ化',
        color: const Color(0xFFBA68C8),
        size: btnSize,
        onTap: onGroup,
      ),
      if (onAlign != null)
        _Btn(
          icon: Icons.align_vertical_center_rounded,
          label: '整列',
          color: const Color(0xFF90CAF9),
          size: btnSize,
          onTap: onAlign!,
        ),
      _Btn(
        icon: Icons.delete_outline_rounded,
        label: '削除',
        color: Colors.redAccent,
        size: btnSize,
        onTap: onDelete,
      ),
    ];

    final mq = MediaQuery.of(context);
    const totalW = 320.0;
    double left = (screenPos.dx - totalW / 2).clamp(8.0, mq.size.width - totalW - 8);
    double top = (screenPos.dy - 120).clamp(8.0, mq.size.height - 160);

    return Stack(children: [
      // 背景タップで閉じる
      Positioned.fill(
        child: GestureDetector(
          onTap: onClose,
          behavior: HitTestBehavior.translucent,
          child: const SizedBox.expand(),
        ),
      ),
      Positioned(
        left: left,
        top: top,
        child: Material(
          color: Colors.transparent,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            // ラベル
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              decoration: BoxDecoration(
                color: const Color(0xFF6C63FF).withValues(alpha: 0.9),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                '$count 個選択中',
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    fontWeight: FontWeight.w700),
              ),
            ),
            const SizedBox(height: 8),
            // ボタン行
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFF1E1E32).withValues(alpha: 0.96),
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                    color: const Color(0xFF6C63FF).withValues(alpha: 0.4)),
                boxShadow: [
                  BoxShadow(
                      color: Colors.black.withValues(alpha: 0.5),
                      blurRadius: 20,
                      offset: const Offset(0, 6)),
                ],
              ),
              child: Wrap(
                spacing: 12,
                runSpacing: 10,
                alignment: WrapAlignment.center,
                children: buttons,
              ),
            ),
          ]),
        ),
      ),
    ]);
  }
}

// ─── 開発者モード: 送信履歴タブ内インライン受信箱 ────────────────────────────────
class _DevHistoryInlineView extends StatefulWidget {
  final MindMapProvider provider;
  const _DevHistoryInlineView({required this.provider});
  @override
  State<_DevHistoryInlineView> createState() => _DevHistoryInlineViewState();
}

class _DevHistoryInlineViewState extends State<_DevHistoryInlineView> {
  List<Map<String, dynamic>>? _inquiries;
  bool _loading = true;
  String? _replyingId;
  final _replyCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _replyCtrl.dispose();
    super.dispose();
  }

  String? _loadError;

  Future<void> _load() async {
    setState(() { _loading = true; _loadError = null; });
    try {
      final list = await widget.provider.fetchAllInquiries();
      if (!mounted) return;
      setState(() { _inquiries = list; _loading = false; });
    } catch (e) {
      if (!mounted) return;
      setState(() { _loading = false; _loadError = e.toString(); });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Center(
          child: CircularProgressIndicator(color: Color(0xFFBA68C8)));
    }
    if (_loadError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.error_outline_rounded,
                color: Colors.redAccent, size: 36),
            const SizedBox(height: 8),
            Text(_loadError!,
                style: const TextStyle(
                    color: Colors.redAccent, fontSize: 11),
                textAlign: TextAlign.center),
            const SizedBox(height: 12),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFFFFB347)),
              icon: const Icon(Icons.refresh_rounded, size: 16),
              label: const Text('再試行'),
              onPressed: _load,
            ),
          ]),
        ),
      );
    }
    if (_inquiries == null || _inquiries!.isEmpty) {
      return Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Icon(Icons.inbox_rounded, color: Colors.white24, size: 40),
          const SizedBox(height: 8),
          const Text('問い合わせはありません',
              style: TextStyle(color: Colors.white38, fontSize: 13)),
          const SizedBox(height: 12),
          TextButton.icon(
            icon: const Icon(Icons.refresh_rounded,
                color: Colors.white38, size: 16),
            label: const Text('更新',
                style: TextStyle(color: Colors.white38)),
            onPressed: _load,
          ),
        ]),
      );
    }
    return Column(children: [
      // ヘッダー
      Row(children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: const Color(0xFFBA68C8).withValues(alpha: 0.15),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.admin_panel_settings_rounded,
                color: Color(0xFFBA68C8), size: 12),
            const SizedBox(width: 4),
            Text('${_inquiries!.length}件',
                style: const TextStyle(
                    color: Color(0xFFBA68C8),
                    fontSize: 11,
                    fontWeight: FontWeight.w700)),
          ]),
        ),
        const Spacer(),
        IconButton(
          icon: const Icon(Icons.refresh_rounded,
              color: Colors.white38, size: 16),
          onPressed: _load,
          tooltip: '更新',
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
        ),
      ]),
      const SizedBox(height: 6),
      Expanded(
        child: ListView.builder(
          itemCount: _inquiries!.length,
          itemBuilder: (_, i) => _buildItem(i),
        ),
      ),
    ]);
  }

  Widget _buildItem(int i) {
    final inq = _inquiries![i];
    final msgId = inq['id'] as String;
    final ts = inq['timestamp'] as String? ?? '';
    final dt = DateTime.tryParse(ts)?.toLocal();
    final dtStr = dt != null
        ? '${dt.month}/${dt.day} ${dt.hour.toString().padLeft(2,'0')}:${dt.minute.toString().padLeft(2,'0')}'
        : '';
    final reply = inq['reply'] as String? ?? '';
    final hasReply = reply.isNotEmpty;
    final uid = (inq['uid'] as String? ?? '');
    final shortUid = uid.length > 8 ? '${uid.substring(0, 6)}...' : uid;
    final isReplying = _replyingId == msgId;
    final status = inq['status'] as String? ?? 'open';

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
            color: hasReply
                ? const Color(0xFF43B97F).withValues(alpha: 0.35)
                : Colors.white.withValues(alpha: 0.08)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        // UID + 日時 + ステータス
        Row(children: [
          Text(shortUid,
              style: const TextStyle(
                  color: Colors.white38,
                  fontSize: 10,
                  fontFamily: 'monospace')),
          const SizedBox(width: 6),
          Text(dtStr,
              style: const TextStyle(color: Colors.white24, fontSize: 10)),
          const Spacer(),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
            decoration: BoxDecoration(
              color: status == 'replied'
                  ? const Color(0xFF43B97F).withValues(alpha: 0.2)
                  : const Color(0xFFFFB347).withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              status == 'replied' ? '返信済' : '未返信',
              style: TextStyle(
                  color: status == 'replied'
                      ? const Color(0xFF43B97F)
                      : const Color(0xFFFFB347),
                  fontSize: 9,
                  fontWeight: FontWeight.w700),
            ),
          ),
        ]),
        const SizedBox(height: 6),
        // メッセージ本文
        Text(inq['message'] as String? ?? '',
            style: const TextStyle(color: Colors.white, fontSize: 12)),
        // 既存の返信
        if (hasReply) ...[
          const SizedBox(height: 6),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: const Color(0xFF43B97F).withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                  color: const Color(0xFF43B97F).withValues(alpha: 0.3)),
            ),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
              const Row(children: [
                Icon(Icons.reply_rounded,
                    color: Color(0xFF43B97F), size: 12),
                SizedBox(width: 4),
                Text('あなたの返信',
                    style: TextStyle(
                        color: Color(0xFF43B97F),
                        fontSize: 10,
                        fontWeight: FontWeight.w600)),
              ]),
              const SizedBox(height: 3),
              Text(reply,
                  style: const TextStyle(
                      color: Colors.white70, fontSize: 12)),
            ]),
          ),
        ],
        // 返信フォーム or 返信ボタン
        if (isReplying) ...[
          const SizedBox(height: 8),
          TextField(
            controller: _replyCtrl,
            maxLines: 3,
            autofocus: true,
            style: const TextStyle(color: Colors.white, fontSize: 12),
            decoration: InputDecoration(
              hintText: '返信を入力...',
              hintStyle:
                  const TextStyle(color: Colors.white24, fontSize: 11),
              filled: true,
              fillColor: Colors.white.withValues(alpha: 0.05),
              border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(6),
                  borderSide: BorderSide.none),
              contentPadding: const EdgeInsets.all(8),
              isDense: true,
            ),
          ),
          const SizedBox(height: 6),
          Row(children: [
            TextButton(
              onPressed: () => setState(() {
                _replyingId = null;
                _replyCtrl.clear();
              }),
              style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 8, vertical: 4),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap),
              child: const Text('キャンセル',
                  style: TextStyle(
                      color: Colors.white38, fontSize: 11)),
            ),
            const Spacer(),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF43B97F),
                  padding: const EdgeInsets.symmetric(
                      horizontal: 12, vertical: 6),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap),
              icon: const Icon(Icons.send_rounded,
                  size: 12, color: Colors.white),
              label: const Text('送信',
                  style: TextStyle(color: Colors.white, fontSize: 12)),
              onPressed: () async {
                if (_replyCtrl.text.trim().isEmpty) return;
                final ok = await widget.provider.replyToInquiry(
                    msgId, _replyCtrl.text);
                if (!mounted) return;
                if (ok) {
                  setState(() {
                    _inquiries![i]['reply'] = _replyCtrl.text;
                    _inquiries![i]['status'] = 'replied';
                    _replyingId = null;
                  });
                  _replyCtrl.clear();
                }
              },
            ),
          ]),
        ] else ...[
          const SizedBox(height: 4),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 8, vertical: 4),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap),
              icon: const Icon(Icons.reply_rounded,
                  size: 13, color: Color(0xFF4FC3F7)),
              label: Text(
                  hasReply ? '返信を編集' : '返信する',
                  style: const TextStyle(
                      color: Color(0xFF4FC3F7), fontSize: 11)),
              onPressed: () => setState(() {
                _replyingId = msgId;
                _replyCtrl.text = reply;
              }),
            ),
          ),
        ],
      ]),
    );
  }
}

/// グループ枠の拡張ハンドル。通常時は完全透明、ホバー時のみ薄く表示。
class _GroupResizeHandle extends StatefulWidget {
  final Color color;
  final void Function(DragUpdateDetails) onPanUpdate;
  const _GroupResizeHandle({required this.color, required this.onPanUpdate});
  @override
  State<_GroupResizeHandle> createState() => _GroupResizeHandleState();
}

class _GroupResizeHandleState extends State<_GroupResizeHandle> {
  bool _hover = false;
  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.resizeDownRight,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanUpdate: widget.onPanUpdate,
        child: AnimatedOpacity(
          opacity: _hover ? 0.4 : 0.0,
          duration: const Duration(milliseconds: 150),
          child: Container(
            decoration: BoxDecoration(
              color: widget.color,
              shape: BoxShape.circle,
            ),
          ),
        ),
      ),
    );
  }
}
