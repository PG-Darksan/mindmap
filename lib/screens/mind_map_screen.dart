import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:vector_math/vector_math_64.dart' show Quad;
import '../models/mind_map_node.dart';
import '../providers/mind_map_provider.dart';
import '../widgets/connection_painter.dart';
import '../widgets/node_widget.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

const double kCanvasSize = 2000.0;

/// アンカーへのスナップ判定距離
const double _kAnchorSnapDist = 28.0;

class MindMapScreen extends StatefulWidget {
  const MindMapScreen({super.key});
  @override
  State<MindMapScreen> createState() => _MindMapScreenState();
}

class _MindMapScreenState extends State<MindMapScreen> {
  final Map<String, TransformationController> _controllers = {};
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

  // 選択中の接続
  NodeConnection? _selectedConnection;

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

  bool get _pauseViewer =>
      _moveModeNodeId != null || _rangeStart != null || _rangeDragging;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _centerOnRoot());
  }

  @override
  void dispose() {
    _overlayEntry?.remove();
    for (final c in _controllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  // ─── TransformationController ────────────────────────────────────────────

  /// デフォルトの拡大率
  static const double _kDefaultScale = 0.7;

  TransformationController _ctrlFor(String pageId) {
    if (!_controllers.containsKey(pageId)) {
      final c = TransformationController();
      _controllers[pageId] = c;
      c.value = _matrixFor(const Offset(900, 900), _kDefaultScale);
    }
    return _controllers[pageId]!;
  }

  Matrix4 _matrixFor(Offset p, [double scale = _kDefaultScale]) {
    final s =
        View.of(context).physicalSize / View.of(context).devicePixelRatio;
    final tx = s.width / 2 - (p.dx + 70) * scale;
    final ty = s.height / 2 - (p.dy + 28) * scale;
    return Matrix4.identity()
      ..translate(tx, ty)
      ..scale(scale);
  }

  void _centerOnRoot() {
    final provider = context.read<MindMapProvider>();
    if (provider.pages.isEmpty) return;
    final root = provider.nodes.values
        .fold<MindMapNode?>(null, (a, n) => a ?? n);
    if (root == null) return;
    _ctrlFor(provider.currentPage.id).value =
        _matrixFor(root.position, _kDefaultScale);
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
      _selectedConnection = null;
      _moveDragAnchor = canvasPos - node.position;
      _movingPos = node.position;
    });
  }

  /// 長押しドラッグ中：位置とスナップ更新
  void _onLongPressNodeMove(Offset globalPos, TransformationController ctrl) {
    if (_moveModeNodeId == null || _moveDragAnchor == null) return;
    final canvasPos = _globalToCanvas(globalPos, ctrl);
    final newPos = canvasPos - _moveDragAnchor!;
    final clampedPos = Offset(
      newPos.dx.clamp(0.0, kCanvasSize - 140.0),
      newPos.dy.clamp(0.0, kCanvasSize - 56.0),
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
  }

  /// 長押しドラッグ終了：ノード位置確定・接続処理
  void _onLongPressNodeEnd() {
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
      }
    } else if (sibParent != null && sibPos != null) {
      // 兄弟スナップ：親ノードに子として接続
      final parent = provider.nodes[sibParent];
      if (parent != null) {
        // 親の右側に接続（east→west）
        provider.connectNodes(
            sibParent, nodeId, AnchorDirection.east, AnchorDirection.west);
        provider.updateNodePosition(nodeId, sibPos);
      }
    } else if (pos != null) {
      provider.updateNodePosition(nodeId, pos);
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

      // 全方向の組み合わせをチェック
      for (final myDir in AnchorDirection.values) {
        final myAnchor = myNode.anchorPoint(myDir);
        for (final otherDir in AnchorDirection.values) {
          final otherAnchor = other.anchorPoint(otherDir);
          final dist = (myAnchor - otherAnchor).distance;
          if (dist < bestDist) {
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
    final nodes = provider.nodes;
    final conns = provider.connections;
    final me = nodes[draggedId];
    if (me == null) return null;

    const double alignThreshold = 30.0;
    const double siblingGap = 20.0;

    for (final conn in conns) {
      final child = nodes[conn.toId];
      final parent = nodes[conn.fromId];
      if (child == null || parent == null) continue;
      if (child.id == draggedId || parent.id == draggedId) continue;

      final childVH = child.visualHeight;
      final meVH = me.visualHeight;

      // 子ノードのX座標と近いか
      final dx = (draggedPos.dx - child.position.dx).abs();
      if (dx < alignThreshold) {
        final myCenter = draggedPos.dy + meVH / 2;
        final childCenter = child.position.dy + childVH / 2;

        Offset snapPos;
        if (myCenter < childCenter) {
          snapPos = Offset(child.position.dx,
              child.position.dy - meVH - siblingGap);
        } else {
          snapPos = Offset(child.position.dx,
              child.position.dy + childVH + siblingGap);
        }

        final dist = (draggedPos - snapPos).distance;
        if (dist < 60.0) {
          return (conn.fromId, snapPos);
        }
      }

      // 子ノードのY座標と近いか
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
    }
    return Offset(
      adjusted.dx.clamp(0.0, kCanvasSize - dragged.width),
      adjusted.dy.clamp(0.0, kCanvasSize - draggedVH),
    );
  }

  // ─── Overlay（アクションボタン） ─────────────────────────────────────────

  void _showActionButtons(String nodeId, TransformationController ctrl) {
    _removeOverlay();
    setState(() => _actionNodeId = nodeId);

    final provider = context.read<MindMapProvider>();
    final node = provider.nodes[nodeId];
    if (node == null) return;

    final screenTop = _canvasToGlobal(
        Offset(node.position.dx + node.width / 2, node.position.dy),
        ctrl);
    final screenBottom = _canvasToGlobal(
        Offset(node.position.dx + node.width / 2,
            node.position.dy + node.visualHeight),
        ctrl);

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
          final prov = context.read<MindMapProvider>();
          prov.deleteNode(nodeId);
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
        nodeColor: node.color,
        nodeWidth: node.width,
        nodeHeight: node.height,
        hasChildren: provider.connections.any((c) => c.fromId == nodeId),
        isCollapsed: node.collapsed,
      ),
    );
    Overlay.of(context).insert(_overlayEntry!);
  }

  void _removeOverlay() {
    _overlayEntry?.remove();
    _overlayEntry = null;
    if (mounted) setState(() => _actionNodeId = null);
  }

  void _resetInteractionState() {
    _removeOverlay();
    _movingPointerId = null;
    _moveDragAnchor = null;
    if (mounted) {
      setState(() {
        _moveModeNodeId = null;
        _movingPos = null;
        _currentSnap = null;
        _selectedConnection = null;
        _rangeStart = null;
        _rangeEnd = null;
        _rangeDragging = false;
        _rangeDragAnchor = null;
        _rangeDragDelta = Offset.zero;
        _siblingGuideParentId = null;
        _siblingGuidePos = null;
      });
    }
  }

  // ─── リンクを開く ──────────────────────────────────────────────────────────

  void _openLink(String url) {
    final videoId = NodeWidget.extractVideoId(url);
    if (videoId != null) {
      // YouTube → WebView で開く
      showModalBottomSheet(
        context: context,
        isScrollControlled: true,
        backgroundColor: Colors.black,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        builder: (_) => _WebViewSheet(
            url: 'https://www.youtube.com/watch?v=$videoId'),
      );
    } else {
      // 汎用リンク → url_launcher で外部ブラウザ
      _launchUrl(url);
    }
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
    // ConnectionPainter に同じロジックを持たせているのでそちらで判定
    final painter = ConnectionPainter(
      nodes: Map.of(provider.nodes),
      connections: List.of(provider.connections),
    );
    final hit = painter.findConnection(canvasPos);
    if (hit != null) {
      setState(() => _selectedConnection = hit);
      _showConnectionDeleteOverlay(hit, globalPos, provider);
    }
  }

  void _showConnectionDeleteOverlay(
      NodeConnection conn, Offset globalPos, MindMapProvider provider) {
    _removeOverlay();
    _overlayEntry = OverlayEntry(
      builder: (_) => _ConnectionActionOverlay(
        screenPos: globalPos,
        onClose: _resetInteractionState,
        onDelete: () {
          _resetInteractionState();
          provider.disconnectNodes(conn.fromId, conn.toId);
        },
      ),
    );
    Overlay.of(context).insert(_overlayEntry!);
  }

  // ─── インラインタイトル編集 ───────────────────────────────────────────

  void _startInlineTitleEdit(BuildContext ctx, MindMapNode node) {
    _removeOverlay();
    final ctrl = TextEditingController();
    showDialog(
      context: ctx,
      barrierColor: Colors.transparent,
      builder: (dctx) => _InlineTitleDialog(
        node: node,
        controller: ctrl,
        onSave: (title) {
          if (title.isNotEmpty) {
            ctx.read<MindMapProvider>().updateNodeTitle(node.id, title);
          }
        },
      ),
    );
  }

  // ─── リンク編集 ──────────────────────────────────────────────────────────

  void _editLink(BuildContext ctx, MindMapNode node) {
    // 既存のURL（youtubeUrl or linkUrl）を初期値に
    final existingUrl = (node.linkUrl ?? '').isNotEmpty
        ? node.linkUrl!
        : (node.youtubeUrl ?? '');
    final ctrl = TextEditingController(text: existingUrl);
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
            onPressed: () {
              final url = ctrl.text.trim();
              final prov = ctx.read<MindMapProvider>();
              // YouTube URLかどうか判定
              final videoId = NodeWidget.extractVideoId(url);
              if (videoId != null) {
                prov.updateNodeYoutube(node.id, url);
                prov.updateNodeLink(node.id, '');
              } else {
                prov.updateNodeLink(node.id, url);
                prov.updateNodeYoutube(node.id, '');
              }
              Navigator.pop(dctx);
            },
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
    showDialog(
      context: ctx,
      builder: (dctx) => AlertDialog(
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
            onPressed: () {
              ctx
                  .read<MindMapProvider>()
                  .updateNodeMemo(node.id, ctrl.text.trim());
              Navigator.pop(dctx);
            },
            style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF43B97F)),
            child: const Text('保存'),
          ),
        ],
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

      return Scaffold(
        backgroundColor: const Color(0xFF0F0F1A),
        drawer: _buildDrawer(context, provider),
        appBar: _buildAppBar(context, provider),
        body: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (e) {
            if (_moveModeNodeId != null) {
              _onMoveModePointerDown(e, ctrl, provider);
            }
          },
          onPointerMove: (e) {
            if (_moveModeNodeId != null) {
              _onMoveModePointerMove(e, ctrl);
            }
          },
          onPointerUp: (e) {
            if (_moveModeNodeId != null) {
              _onMoveModePointerUp(e);
            }
          },
          onPointerCancel: (e) {
            if (_moveModeNodeId != null) {
              _onMoveModePointerCancel(e);
            }
          },
          child: _buildCanvas(context, provider, ctrl),
        ),
        floatingActionButton: _moveModeNodeId == null
            ? _buildFab(context, provider, ctrl)
            : null,
      );
    });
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
            IconButton(
              icon: const Icon(Icons.copy_rounded, color: Color(0xFF4FC3F7)),
              tooltip: '他ページにコピー',
              onPressed: () =>
                  _showCopyToPageDialog(context, provider),
            ),
            IconButton(
              icon: const Icon(Icons.delete_outline,
                  color: Colors.redAccent),
              tooltip: '選択を削除',
              onPressed: () => _confirmDeleteSelected(context, provider),
            ),
          ],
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
          IconButton(
            icon:
                const Icon(Icons.center_focus_strong, color: Colors.white70),
            onPressed: _centerOnRoot,
          ),
          IconButton(
            icon: const Icon(Icons.select_all_rounded,
                color: Colors.white70),
            tooltip: '範囲選択',
            onPressed: () {
              _removeOverlay();
              setState(() {
                _rangeSelectMode = true;
                _rangeSelectedIds.clear();
              });
            },
          ),
          IconButton(
            icon: const Icon(Icons.add_box_outlined, color: Colors.white70),
            onPressed: () => _addPageDialog(context, provider),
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
            },
            itemBuilder: (_) => [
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
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(vertical: 6),
              itemCount: provider.pages.length,
              itemBuilder: (_, i) {
                final isActive = i == provider.currentPageIndex;
                final page = provider.pages[i];
                return _DrawerTile(
                  page: page,
                  isActive: isActive,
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
                  .clamp(0.0, kCanvasSize - node.width),
              (node.position.dy + _rangeDragDelta.dy)
                  .clamp(0.0, kCanvasSize - node.height),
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
      scaleEnabled: !_pauseViewer && !isRangeMode,
      builder: (BuildContext context, Quad viewport) {
        return GestureDetector(
          behavior: isRangeMode
              ? HitTestBehavior.opaque
              : HitTestBehavior.translucent,
          onPanStart: isRangeMode && !_rangeDragging
              ? (details) {
                  final canvasPos =
                      _globalToCanvas(details.globalPosition, ctrl);
                  // 選択済みノード上でドラッグ開始→範囲ドラッグ
                  if (_rangeSelectedIds.isNotEmpty) {
                    for (final id in _rangeSelectedIds) {
                      final n = nodes[id];
                      if (n == null) continue;
                      final r = Rect.fromLTWH(
                          n.position.dx, n.position.dy, n.width, n.height);
                      if (r.contains(canvasPos)) {
                        setState(() {
                          _rangeDragging = true;
                          _rangeDragAnchor = canvasPos;
                          _rangeDragDelta = Offset.zero;
                        });
                        return;
                      }
                    }
                  }
                  // それ以外→範囲選択矩形
                  setState(() {
                    _rangeStart = canvasPos;
                    _rangeEnd = canvasPos;
                  });
                }
              : null,
          onPanUpdate: isRangeMode
              ? (details) {
                  final canvasPos =
                      _globalToCanvas(details.globalPosition, ctrl);
                  if (_rangeDragging && _rangeDragAnchor != null) {
                    setState(() {
                      _rangeDragDelta = canvasPos - _rangeDragAnchor!;
                    });
                  } else {
                    setState(() {
                      _rangeEnd = canvasPos;
                    });
                  }
                }
              : null,
          onPanEnd: isRangeMode
              ? (_) {
                  if (_rangeDragging) {
                    // ドラッグ確定：全選択ノードを移動
                    final provider = context.read<MindMapProvider>();
                    provider.moveNodes(
                        Set.of(_rangeSelectedIds), _rangeDragDelta);
                    setState(() {
                      _rangeDragging = false;
                      _rangeDragAnchor = null;
                      _rangeDragDelta = Offset.zero;
                    });
                  } else {
                    // 範囲選択確定
                    if (_rangeStart != null && _rangeEnd != null) {
                      final rect = Rect.fromPoints(_rangeStart!, _rangeEnd!);
                      for (final node in nodes.values) {
                        final nodeRect = Rect.fromLTWH(node.position.dx,
                            node.position.dy, node.width, node.height);
                        if (rect.overlaps(nodeRect)) {
                          _rangeSelectedIds.add(node.id);
                        }
                      }
                    }
                    setState(() {
                      _rangeStart = null;
                      _rangeEnd = null;
                    });
                  }
                }
              : null,
          child: SizedBox(
            width: kCanvasSize,
            height: kCanvasSize,
            child: Stack(
              key: _canvasKey,
              clipBehavior: Clip.none,
              children: [
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: isRangeMode ? null : _resetInteractionState,
                    child: const SizedBox.expand(),
                  ),
                ),

                RepaintBoundary(
                  child: CustomPaint(
                    size: const Size(kCanvasSize, kCanvasSize),
                    painter: _GridPainter(),
                  ),
                ),
                CustomPaint(
                  size: const Size(kCanvasSize, kCanvasSize),
                  painter: ConnectionPainter(
                      nodes: _movingNodes(nodes),
                      connections: connections,
                      selectedConnection: _selectedConnection),
                ),

                // 接続線のタップ判定レイヤー（ノードの下）
                if (!isMoveMode && !isRangeMode)
                  Positioned.fill(
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onTapUp: (details) {
                        _onConnectionTap(
                            details.globalPosition, ctrl, provider);
                      },
                    ),
                  ),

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
                          .clamp(0.0, kCanvasSize - node.width),
                      (node.position.dy + _rangeDragDelta.dy)
                          .clamp(0.0, kCanvasSize - node.height),
                    );
                    dragging = true;
                  }
                  return NodeWidget(
                    key: ValueKey(node.id),
                    node: node,
                    isSelected: _actionNodeId == node.id ||
                        isMove ||
                        isRangeSelected,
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
                                setState(
                                    () => _selectedConnection = null);
                                _showActionButtons(node.id, ctrl);
                              },
                    onDoubleTap: (isMoveMode || isRangeMode)
                        ? null
                        : () => _startInlineTitleEdit(context, node),
                    onLongPressStart:
                        (isMoveMode && !isMove) || isRangeMode
                            ? null
                            : (globalPos) => _onLongPressNodeStart(
                                node.id, globalPos, ctrl),
                    onLongPressMoveUpdate: isRangeMode
                        ? null
                        : (globalPos) =>
                            _onLongPressNodeMove(globalPos, ctrl),
                    onLongPressEnd:
                        isRangeMode ? null : _onLongPressNodeEnd,
                    onThumbnailTap: _nodeHasLink(node)
                        ? () => _openLink(_nodeGetLink(node))
                        : null,
                  );
                }),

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
              ],
            ),
          ),
        );
      },
    );
  }

  bool _nodeHasLink(MindMapNode node) {
    return (node.youtubeUrl ?? '').isNotEmpty ||
        (node.linkUrl ?? '').isNotEmpty;
  }

  String _nodeGetLink(MindMapNode node) {
    if ((node.linkUrl ?? '').isNotEmpty) return node.linkUrl!;
    return node.youtubeUrl ?? '';
  }

  // ─── FAB ─────────────────────────────────────────────────────────────────

  Widget _buildFab(BuildContext context, MindMapProvider provider,
      TransformationController ctrl) {
    return FloatingActionButton(
      onPressed: () {
        _removeOverlay();
        final s = View.of(context).physicalSize /
            View.of(context).devicePixelRatio;
        final center =
            _globalToCanvas(Offset(s.width / 2, s.height / 2), ctrl);
        provider.addNodeAtCenter(center - const Offset(70, 28));
      },
      backgroundColor: const Color(0xFF6C63FF),
      tooltip: '新しいノードを追加',
      child: const Icon(Icons.add, color: Colors.white),
    );
  }

  // ─── ページダイアログ ─────────────────────────────────────────────────────

  void _addPageDialog(BuildContext context, MindMapProvider provider) {
    final ctrl = TextEditingController();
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
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('キャンセル',
                  style: TextStyle(color: Colors.white54))),
          ElevatedButton(
            onPressed: () {
              final name = ctrl.text.trim();
              Navigator.pop(ctx);
              provider.addPage(name: name.isEmpty ? null : name);
              WidgetsBinding.instance
                  .addPostFrameCallback((_) => _centerOnRoot());
            },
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
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('キャンセル',
                  style: TextStyle(color: Colors.white54))),
          ElevatedButton(
            onPressed: () {
              final name = ctrl.text.trim();
              if (name.isNotEmpty) provider.renamePage(index, name);
              Navigator.pop(ctx);
            },
            style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF6C63FF)),
            child: const Text('変更'),
          ),
        ],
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
              if (i == currentIdx) return const SizedBox.shrink();
              return ListTile(
                leading: const Icon(Icons.map_outlined,
                    color: Colors.white54, size: 18),
                title: Text(pages[i].name,
                    style: const TextStyle(
                        color: Colors.white, fontSize: 14)),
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
}

// ─── インラインタイトル編集ダイアログ ─────────────────────────────────────────

class _InlineTitleDialog extends StatefulWidget {
  final MindMapNode node;
  final TextEditingController controller;
  final void Function(String) onSave;
  const _InlineTitleDialog({
    required this.node,
    required this.controller,
    required this.onSave,
  });
  @override
  State<_InlineTitleDialog> createState() => _InlineTitleDialogState();
}

class _InlineTitleDialogState extends State<_InlineTitleDialog> {
  @override
  void initState() {
    super.initState();
  }

  void _submit() {
    widget.onSave(widget.controller.text.trim());
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: _submit,
      child: Scaffold(
        backgroundColor: Colors.black.withValues(alpha: 0.5),
        body: Center(
          child: Container(
            width: 260,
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
                  const Text('ノード名を編集',
                      style: TextStyle(
                          color: Colors.white54,
                          fontSize: 11,
                          fontWeight: FontWeight.w500)),
                ]),
                const SizedBox(height: 10),
                GestureDetector(
                  onTap: () {},
                  child: TextField(
                    controller: widget.controller,
                    autofocus: true,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w700),
                    decoration: InputDecoration(
                      filled: true,
                      fillColor: Colors.white.withValues(alpha: 0.06),
                      hintText: widget.node.title,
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
    );
  }
}

// ─── 接続削除オーバーレイ ──────────────────────────────────────────────────────

class _ConnectionActionOverlay extends StatefulWidget {
  final Offset screenPos;
  final VoidCallback onClose;
  final VoidCallback onDelete;
  const _ConnectionActionOverlay({
    required this.screenPos,
    required this.onClose,
    required this.onDelete,
  });
  @override
  State<_ConnectionActionOverlay> createState() =>
      _ConnectionActionOverlayState();
}

class _ConnectionActionOverlayState extends State<_ConnectionActionOverlay>
    with SingleTickerProviderStateMixin {
  late AnimationController _anim;
  late Animation<double> _scale;

  @override
  void initState() {
    super.initState();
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
    const double btnSize = 48.0;
    const double barW = btnSize + 24 + 24;
    final mq = MediaQuery.of(context);
    double left = widget.screenPos.dx - barW / 2;
    double top = widget.screenPos.dy - btnSize - 32;
    left = left.clamp(8.0, mq.size.width - barW - 8.0);
    top = top.clamp(mq.padding.top + 64.0, mq.size.height - 160.0);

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
              padding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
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
                  const Text('接続を削除',
                      style: TextStyle(
                          color: Colors.white54,
                          fontSize: 10,
                          fontWeight: FontWeight.w500)),
                  const SizedBox(height: 8),
                  _Btn(
                    icon: Icons.link_off_rounded,
                    label: '削除',
                    color: Colors.red.shade400,
                    size: btnSize,
                    onTap: widget.onDelete,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ]);
  }
}

// ─── Overlay: 上にボタン、下にカラーバー＋サイズ調整 ──────────────────────────

class _ActionOverlay extends StatefulWidget {
  final Offset screenTopPos;
  final Offset screenBottomPos;
  final VoidCallback onClose;
  final VoidCallback onEdit;
  final VoidCallback onMemo;
  final VoidCallback onLink;
  final VoidCallback onDelete;
  final void Function(Color) onColor;
  final VoidCallback onCollapse;
  final void Function(double w, double h) onSizeChanged;
  final Color nodeColor;
  final double nodeWidth;
  final double nodeHeight;
  final bool hasChildren;
  final bool isCollapsed;
  const _ActionOverlay({
    required this.screenTopPos,
    required this.screenBottomPos,
    required this.onClose,
    required this.onEdit,
    required this.onMemo,
    required this.onLink,
    required this.onDelete,
    required this.onColor,
    required this.onCollapse,
    required this.onSizeChanged,
    required this.nodeColor,
    required this.nodeWidth,
    required this.nodeHeight,
    required this.hasChildren,
    required this.isCollapsed,
  });
  @override
  State<_ActionOverlay> createState() => _ActionOverlayState();
}

class _ActionOverlayState extends State<_ActionOverlay>
    with SingleTickerProviderStateMixin {
  late AnimationController _anim;
  late Animation<double> _scale;
  late double _w;
  late double _h;

  static const _colorPalette = [
    Color(0xFF6C63FF),
    Color(0xFF43B97F),
    Color(0xFFFF6B6B),
    Color(0xFFFFB347),
    Color(0xFF4FC3F7),
    Color(0xFFBA68C8),
    Color(0xFFE53935),
    Color(0xFF00897B),
  ];

  @override
  void initState() {
    super.initState();
    _w = widget.nodeWidth;
    _h = widget.nodeHeight;
    _anim = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 180));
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
    const double btnSize = 40.0;
    const double btnGap = 6.0;
    final int count = widget.hasChildren ? 5 : 4;
    final double topBarW = btnSize * count + btnGap * (count - 1) + 24;
    const double bottomBarW = 220.0;
    final mq = MediaQuery.of(context);

    // 上部: ボタン
    double topLeft = widget.screenTopPos.dx - topBarW / 2;
    double topTop = widget.screenTopPos.dy - btnSize - 56;
    topLeft = topLeft.clamp(8.0, mq.size.width - topBarW - 8.0);
    topTop = topTop.clamp(mq.padding.top + 8.0, mq.size.height - 100.0);

    // 下部: カラー＋サイズ
    double bottomLeft = widget.screenBottomPos.dx - bottomBarW / 2;
    double bottomTop = widget.screenBottomPos.dy + 12;
    bottomLeft = bottomLeft.clamp(8.0, mq.size.width - bottomBarW - 8.0);
    bottomTop =
        bottomTop.clamp(mq.padding.top + 8.0, mq.size.height - 160.0);

    return Stack(children: [
      Positioned.fill(
        child: GestureDetector(
          onTap: widget.onClose,
          behavior: HitTestBehavior.translucent,
          child: const SizedBox.expand(),
        ),
      ),
      // ── 上: アクションボタン ──
      Positioned(
        left: topLeft,
        top: topTop,
        child: ScaleTransition(
          scale: _scale,
          alignment: Alignment.bottomCenter,
          child: Material(
            color: Colors.transparent,
            child: Container(
              padding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: _barDecoration(),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                _Btn(icon: Icons.edit_rounded, label: '編集',
                    color: const Color(0xFF4FC3F7), size: btnSize,
                    onTap: widget.onEdit),
                const SizedBox(width: btnGap),
                _Btn(icon: Icons.note_rounded, label: 'メモ',
                    color: const Color(0xFF43B97F), size: btnSize,
                    onTap: widget.onMemo),
                const SizedBox(width: btnGap),
                _Btn(icon: Icons.link_rounded, label: 'リンク',
                    color: const Color(0xFFFFB347), size: btnSize,
                    onTap: widget.onLink),
                if (widget.hasChildren) ...[
                  const SizedBox(width: btnGap),
                  _Btn(
                      icon: widget.isCollapsed
                          ? Icons.unfold_more_rounded
                          : Icons.unfold_less_rounded,
                      label: widget.isCollapsed ? '展開' : '格納',
                      color: const Color(0xFF7E57C2), size: btnSize,
                      onTap: widget.onCollapse),
                ],
                const SizedBox(width: btnGap),
                _Btn(icon: Icons.delete_rounded, label: '削除',
                    color: Colors.red.shade400, size: btnSize,
                    onTap: widget.onDelete),
              ]),
            ),
          ),
        ),
      ),
      // ── 下: カラーバー＋サイズ調整 ──
      Positioned(
        left: bottomLeft,
        top: bottomTop,
        child: ScaleTransition(
          scale: _scale,
          alignment: Alignment.topCenter,
          child: Material(
            color: Colors.transparent,
            child: Container(
              width: bottomBarW,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: _barDecoration(),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // カラーパレット
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: _colorPalette.map((c) {
                      final isActive = c.value == widget.nodeColor.value;
                      return GestureDetector(
                        onTap: () => widget.onColor(c),
                        child: Container(
                          width: 22, height: 22,
                          margin: const EdgeInsets.symmetric(horizontal: 1.5),
                          decoration: BoxDecoration(
                            color: c, shape: BoxShape.circle,
                            border: isActive
                                ? Border.all(color: Colors.white, width: 2.5)
                                : Border.all(
                                    color: Colors.white.withValues(alpha: 0.2),
                                    width: 1),
                            boxShadow: isActive
                                ? [BoxShadow(
                                    color: c.withValues(alpha: 0.5),
                                    blurRadius: 6, spreadRadius: 1)]
                                : null,
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 10),
                  // 横幅スライダー
                  Row(children: [
                    const Icon(Icons.swap_horiz_rounded,
                        color: Colors.white38, size: 14),
                    const SizedBox(width: 4),
                    const Text('横',
                        style: TextStyle(color: Colors.white38, fontSize: 10)),
                    Expanded(
                      child: SliderTheme(
                        data: SliderThemeData(
                          trackHeight: 3,
                          thumbShape: const RoundSliderThumbShape(
                              enabledThumbRadius: 6),
                          activeTrackColor: const Color(0xFF4FC3F7),
                          inactiveTrackColor:
                              Colors.white.withValues(alpha: 0.1),
                          thumbColor: Colors.white,
                          overlayShape: const RoundSliderOverlayShape(
                              overlayRadius: 12),
                        ),
                        child: Slider(
                          value: _w,
                          min: 80,
                          max: 300,
                          onChanged: (v) {
                            setState(() => _w = v);
                            widget.onSizeChanged(_w, _h);
                          },
                        ),
                      ),
                    ),
                    Text('${_w.round()}',
                        style: const TextStyle(
                            color: Colors.white38, fontSize: 10)),
                  ]),
                  // 高さスライダー
                  Row(children: [
                    const Icon(Icons.height_rounded,
                        color: Colors.white38, size: 14),
                    const SizedBox(width: 4),
                    const Text('縦',
                        style: TextStyle(color: Colors.white38, fontSize: 10)),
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
                          overlayShape: const RoundSliderOverlayShape(
                              overlayRadius: 12),
                        ),
                        child: Slider(
                          value: _h,
                          min: 36,
                          max: 120,
                          onChanged: (v) {
                            setState(() => _h = v);
                            widget.onSizeChanged(_w, _h);
                          },
                        ),
                      ),
                    ),
                    Text('${_h.round()}',
                        style: const TextStyle(
                            color: Colors.white38, fontSize: 10)),
                  ]),
                ],
              ),
            ),
          ),
        ),
      ),
    ]);
  }

  BoxDecoration _barDecoration() => BoxDecoration(
        color: const Color(0xFF1A1A30),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: Colors.white.withValues(alpha: 0.15)),
        boxShadow: [
          BoxShadow(
              color: Colors.black.withValues(alpha: 0.6),
              blurRadius: 24,
              offset: const Offset(0, 8))
        ],
      );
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


// ─── 汎用 WebView シート ────────────────────────────────────────────────────

class _WebViewSheet extends StatefulWidget {
  final String url;
  const _WebViewSheet({required this.url});
  @override
  State<_WebViewSheet> createState() => _WebViewSheetState();
}

class _WebViewSheetState extends State<_WebViewSheet> {
  late final WebViewController _wvController;
  bool _loading = true;
  String _currentTitle = '';

  @override
  void initState() {
    super.initState();
    _wvController = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..setUserAgent(
          'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36')
      ..setNavigationDelegate(NavigationDelegate(
        onPageFinished: (url) {
          if (mounted) setState(() => _loading = false);
          _wvController.getTitle().then((title) {
            if (mounted && title != null) {
              setState(() => _currentTitle = title);
            }
          });
        },
        onNavigationRequest: (request) {
          return NavigationDecision.navigate;
        },
      ))
      ..loadRequest(Uri.parse(widget.url));
  }

  @override
  Widget build(BuildContext context) {
    final screenH = MediaQuery.of(context).size.height;
    // URLからドメイン名を抽出して表示
    final uri = Uri.tryParse(widget.url);
    final host = uri?.host ?? widget.url;

    return SizedBox(
      height: screenH * 0.85,
      child: Column(children: [
        Container(
          margin: const EdgeInsets.symmetric(vertical: 10),
          width: 40, height: 4,
          decoration: BoxDecoration(color: Colors.white24, borderRadius: BorderRadius.circular(2)),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          child: Row(children: [
            Container(
              width: 24, height: 24,
              decoration: const BoxDecoration(color: Color(0xFF4FC3F7), shape: BoxShape.circle),
              child: const Icon(Icons.language_rounded, color: Colors.white, size: 16),
            ),
            const SizedBox(width: 10),
            Expanded(child: Text(
                _currentTitle.isNotEmpty ? _currentTitle : host,
                style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.bold),
                overflow: TextOverflow.ellipsis)),
            IconButton(
              icon: const Icon(Icons.close, color: Colors.white54, size: 20),
              onPressed: () => Navigator.pop(context),
            ),
          ]),
        ),
        Expanded(
          child: Stack(children: [
            ClipRRect(
              borderRadius: const BorderRadius.vertical(bottom: Radius.circular(20)),
              child: WebViewWidget(controller: _wvController),
            ),
            if (_loading)
              const Center(child: CircularProgressIndicator(
                  valueColor: AlwaysStoppedAnimation<Color>(Color(0xFF4FC3F7)))),
          ]),
        ),
      ]),
    );
  }
}

// ─── Drawer タイル ────────────────────────────────────────────────────────────

class _DrawerTile extends StatelessWidget {
  final dynamic page;
  final bool isActive;
  final VoidCallback onTap, onRename;
  final VoidCallback? onDelete;
  const _DrawerTile(
      {required this.page,
      required this.isActive,
      required this.onTap,
      required this.onRename,
      this.onDelete});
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
        contentPadding: const EdgeInsets.only(left: 12, right: 4),
        leading: Icon(isActive ? Icons.map : Icons.map_outlined,
            size: 16,
            color: isActive ? const Color(0xFF6C63FF) : Colors.white38),
        title: Text(page.name,
            style: TextStyle(
              color: isActive ? Colors.white : Colors.white60,
              fontSize: 13,
              fontWeight: isActive ? FontWeight.bold : FontWeight.normal,
            ),
            overflow: TextOverflow.ellipsis),
        subtitle: Text('${page.nodes.length} ノード',
            style: const TextStyle(color: Colors.white30, fontSize: 10)),
        trailing: PopupMenuButton<String>(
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
        onTap: onTap,
      ),
    );
  }
}

// ─── グリッド背景 ─────────────────────────────────────────────────────────────

class _GridPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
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

  @override
  bool shouldRepaint(_GridPainter _) => false;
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
