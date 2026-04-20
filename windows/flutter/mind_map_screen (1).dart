import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:vector_math/vector_math_64.dart' show Quad;
import '../models/mind_map_node.dart';
import '../providers/mind_map_provider.dart';
import '../widgets/connection_painter.dart';
import '../widgets/node_widget.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:open_filex/open_filex.dart';

const double kCanvasBaseSize = 2000.0;

/// ノードが端に近い場合にキャンバスを拡張する
double computeCanvasSize(Map<String, MindMapNode> nodes) {
  double maxExtent = kCanvasBaseSize;
  for (final node in nodes.values) {
    final right = node.position.dx + node.width + 200;
    final bottom = node.position.dy + node.visualHeight + 200;
    if (right > maxExtent) maxExtent = right;
    if (bottom > maxExtent) maxExtent = bottom;
  }
  // 500刻みで切り上げ
  return ((maxExtent / 500).ceil() * 500).toDouble();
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

  // スクロール固定
  // ↔ボタンON(_lockH=true) → 横方向の移動を固定（上下のみ動ける）
  // ↕ボタンON(_lockV=true) → 縦方向の移動を固定（左右のみ動ける）
  // デフォルト: ↕がON → 上下固定 → 左右のみ動ける
  bool _lockH = false;
  bool _lockV = true;
  bool _lockScale = true;

  // 中央表示の基準ノードID
  String? _centerTargetNodeId;

  // 下部ツールバー開閉
  bool _bottomBarOpen = true;

  // プレイリスト「続きを出す」ノード情報
  final Map<String, _PlaylistLoadMoreData> _playlistLoadMoreInfo = {};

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
    if (_lockScale) {
      final curScale = cur.getMaxScaleOnAxis();
      final prevScale = prev.getMaxScaleOnAxis();
      if ((curScale - prevScale).abs() > 0.001) {
        ctrl.value = prev;
        _lastMatrix = prev.clone();
        return;
      }
    }

    if (needFix) {
      final fixed = Matrix4.copy(cur);
      fixed.setTranslationRaw(tx, ty, 0);
      ctrl.value = fixed;
    }
    _lastMatrix = ctrl.value.clone();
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
    MindMapNode? target;
    if (_centerTargetNodeId != null) {
      target = provider.nodes[_centerTargetNodeId!];
    }
    target ??= provider.nodes.values
        .fold<MindMapNode?>(null, (a, n) => a ?? n);
    if (target == null) return;
    _ctrlFor(provider.currentPage.id).value =
        _matrixFor(target.position, _kDefaultScale);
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

      // ノードのanchorModeで許可された方向のみチェック
      final myDirs = anchorsForMode(myNode.anchorMode);
      for (final myDir in myDirs) {
        final myAnchor = myNode.anchorPoint(myDir);
        final otherDirs = anchorsForMode(other.anchorMode);
        for (final otherDir in otherDirs) {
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
        final myCenter = draggedPos.dy + me.height / 2;
        final childCenter = child.position.dy + child.height / 2;

        Offset snapPos;
        if (myCenter < childCenter) {
          // 上にスナップ
          snapPos = Offset(child.position.dx,
              child.position.dy - me.height - siblingGap);
        } else {
          // 下にスナップ
          snapPos = Offset(child.position.dx,
              child.position.dy + child.height + siblingGap);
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
    Offset adjusted = pos;
    for (int attempt = 0; attempt < 10; attempt++) {
      bool overlapped = false;
      for (final other in provider.nodes.values) {
        if (other.id == nodeId) continue;
        final ovh = other.visualHeight;
        // 矩形の重なり判定
        if (adjusted.dx < other.position.dx + other.width + 8 &&
            adjusted.dx + w + 8 > other.position.dx &&
            adjusted.dy < other.position.dy + ovh + 8 &&
            adjusted.dy + vh + 8 > other.position.dy) {
          // 下にずらす
          adjusted = Offset(adjusted.dx,
              other.position.dy + ovh + 16);
          overlapped = true;
          break;
        }
      }
      if (!overlapped) break;
    }
    return adjusted;
  }

  // ─── Overlay（アクションボタン） ─────────────────────────────────────────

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
        onSearch: () {
          _removeOverlay();
          final n = context.read<MindMapProvider>().nodes[nodeId];
          if (n != null) _searchNodeTitle(n.title);
        },
        onCycleAnchor: () {
          context.read<MindMapProvider>().cycleAnchorMode(nodeId);
          // オーバーレイ再表示で状態反映
          _removeOverlay();
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _showActionButtons(nodeId, ctrl);
          });
        },
        onAttach: () {
          _removeOverlay();
          _attachFileToNode(context, context.read<MindMapProvider>(), nodeId);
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
    _overlayEntry?.remove();
    _overlayEntry = null;
    if (mounted) setState(() => _actionNodeId = null);
  }

  // ─── 子要素付き削除確認 ──────────────────────────────────────────────────

  void _deleteNodeWithChildCheck(BuildContext ctx, String nodeId) {
    final provider = ctx.read<MindMapProvider>();
    final descendants = provider.getDescendants(nodeId);
    if (descendants.isEmpty) {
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
              // 親のみ削除
              provider.deleteNode(nodeId);
            },
            child: const Text('親のみ削除',
                style: TextStyle(color: Colors.white54)),
          ),
          ElevatedButton(
            onPressed: () {
              Navigator.pop(dctx);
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
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.black,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => _WebViewSheet(
          url: 'https://www.google.com/search?q=$query'),
    );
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
    final searchUrl =
        'https://m.youtube.com/results?search_query=${Uri.encodeComponent(keyword)}';

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.black,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => _YoutubeSearchSheet(
        keyword: keyword,
        count: count,
        minMinutes: minMinutes,
        maxMinutes: maxMinutes,
        searchUrl: searchUrl,
        onResults: (videoIds, titles) {
          final s = View.of(context).physicalSize /
              View.of(context).devicePixelRatio;
          final center =
              _globalToCanvas(Offset(s.width / 2, s.height / 2), ctrl);
          final basePos = center - const Offset(100, 50);
          // 最初の10件を生成
          final result = provider.addYoutubeNodes(
              keyword, videoIds, titles, basePos,
              startIndex: 0, batchSize: 10);
          final parentId = result.$1;
          final remaining = result.$2;
          // 11件以上ある場合「続きを出力」ボタン表示
          if (remaining > 0 && parentId.isNotEmpty && mounted) {
            _showLoadMoreSnackBar(
                keyword, videoIds, titles, basePos, 10, parentId, provider);
          }
        },
      ),
    );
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
      String videoId, String nodeId, MindMapProvider provider) {
    // oEmbed APIでタイトル取得（軽量・認証不要）
    final url = Uri.parse(
        'https://www.youtube.com/oembed?url=https://www.youtube.com/watch?v=$videoId&format=json');
    // ignore: avoid_dynamic_calls
    Future(() async {
      try {
        final response = await Uri.https('noembed.com', '/embed', {
          'url': 'https://www.youtube.com/watch?v=$videoId',
        }).toString();
        // noembedは使えないのでWebViewで取得する代わりにシンプルなアプローチ
      } catch (_) {}
    });

    // WebViewを一瞬だけ開いてタイトル取得
    late final WebViewController wvc;
    wvc = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0x00000000))
      ..setUserAgent(
          'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 Chrome/120.0.0.0 Mobile Safari/537.36')
      ..addJavaScriptChannel('FlutterTitle',
          onMessageReceived: (msg) {
        final title = msg.message.trim();
        if (title.isNotEmpty && title != 'YouTube' && mounted) {
          provider.updateNodeTitle(nodeId, title);
        }
      })
      ..setNavigationDelegate(NavigationDelegate(
        onPageFinished: (_) {
          Future.delayed(const Duration(seconds: 2), () {
            wvc.runJavaScript('''
              (function() {
                try {
                  var t = document.title || '';
                  t = t.replace(/ - YouTube\$/, '').trim();
                  if (t) FlutterTitle.postMessage(t);
                } catch(e) {}
              })();
            ''');
          });
        },
      ))
      ..loadRequest(Uri.parse(
          'https://m.youtube.com/watch?v=$videoId'));
  }

  // ─── YouTubeプレイリスト展開 ────────────────────────────────────────────────

  String? _extractPlaylistId(String url) {
    final m = RegExp(r'[?&]list=([a-zA-Z0-9_-]+)').firstMatch(url);
    return m?.group(1);
  }

  void _loadPlaylistVideos(
      String playlistId, MindMapNode parentNode, MindMapProvider provider) {
    final url =
        'https://m.youtube.com/playlist?list=$playlistId';
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.black,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => _PlaylistExtractSheet(
        url: url,
        playlistId: playlistId,
        onResults: (videoIds, titles) {
          final basePos = Offset(
              parentNode.position.dx + 200, parentNode.position.dy);
          final result = provider.addPlaylistNodes(
            playlistId,
            videoIds,
            titles,
            basePos,
            parentNodeId: parentNode.id,
            startIndex: 0,
            batchSize: 5,
          );
          final pId = result.$1;
          final remaining = result.$2;
          final loadMoreId = result.$3;
          if (remaining > 0 && loadMoreId != null) {
            _playlistLoadMoreInfo[loadMoreId] = _PlaylistLoadMoreData(
              playlistId: playlistId,
              videoIds: videoIds,
              titles: titles,
              basePos: basePos,
              nextStart: 5,
              parentId: pId,
            );
          }
        },
      ),
    );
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

    if (newRemaining > 0 && newLoadMoreId != null) {
      _playlistLoadMoreInfo[newLoadMoreId] = _PlaylistLoadMoreData(
        playlistId: data.playlistId,
        videoIds: data.videoIds,
        titles: data.titles,
        basePos: data.basePos,
        nextStart: data.nextStart + 5,
        parentId: newParentId,
      );
    }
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

  void _openNodeLink(MindMapNode node) {
    final url = _nodeGetLink(node);
    final videoId = NodeWidget.extractVideoId(url);

    // Windows / macOS / Linux はWebViewが使えないのでブラウザで開く
    final isDesktop = !kIsWeb &&
        (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

    if (videoId != null) {
      if (isDesktop) {
        _launchUrl('https://www.youtube.com/watch?v=$videoId');
        return;
      }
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

      showModalBottomSheet(
        context: context,
        isScrollControlled: true,
        backgroundColor: Colors.black,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        builder: (_) => _WebViewSheet(
          url: playlist[startIdx],
          playlist: playlist,
          startIndex: startIdx,
        ),
      );
    } else {
      _launchUrl(url);
    }
  }

  void _openLink(String url) {
    final videoId = NodeWidget.extractVideoId(url);
    final isDesktop = !kIsWeb &&
        (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

    if (videoId != null) {
      if (isDesktop) {
        _launchUrl('https://www.youtube.com/watch?v=$videoId');
        return;
      }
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
              // プレイリストURL検出
              final playlistId = _extractPlaylistId(url);
              if (playlistId != null) {
                Navigator.pop(dctx);
                _loadPlaylistVideos(playlistId, node, prov);
                return;
              }
              // YouTube URLかどうか判定
              final videoId = NodeWidget.extractVideoId(url);
              if (videoId != null) {
                prov.updateNodeYoutube(node.id, url);
                prov.updateNodeLink(node.id, '');
                Navigator.pop(dctx);
                // 動画タイトルを自動取得してノードタイトルに設定
                _fetchYoutubeTitle(videoId, node.id, prov);
              } else {
                prov.updateNodeLink(node.id, url);
                prov.updateNodeYoutube(node.id, '');
                Navigator.pop(dctx);
              }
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
        body: Stack(
          children: [
            Listener(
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
        // 下部ツールバー
        if (_moveModeNodeId == null)
          _buildBottomToolBar(context, provider, ctrl),
          ],
        ),
      );
    });
  }

  // YouTube FABを左下に表示するためのボディ内Stack — 廃止: _buildBottomToolBar に統合

  // ─── 下部ツールバー（横並び） ───────────────────────────────────────────────

  Widget _buildBottomToolBar(BuildContext context, MindMapProvider provider,
      TransformationController ctrl) {
    final isDesktop = !kIsWeb &&
        (Platform.isWindows || Platform.isMacOS || Platform.isLinux);
    return Positioned(
      right: 0,
      left: 0,
      bottom: 0,
      child: SafeArea(
        child: Padding(
          padding: EdgeInsets.only(bottom: isDesktop ? 10 : 6),
          child: _bottomBarOpen
              ? Row(
                  children: [
                    Expanded(
                      child: Container(
                        margin: EdgeInsets.only(
                            left: isDesktop ? 16 : 12,
                            right: isDesktop ? 8 : 4),
                        padding: EdgeInsets.symmetric(
                            horizontal: isDesktop ? 8 : 4,
                            vertical: isDesktop ? 10 : 5),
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
                              icon: Icons.video_library_rounded,
                              label: 'YouTube',
                              color: const Color(0xFFE53935),
                              onTap: () {
                                _removeOverlay();
                                _showYoutubeAutoGenDialog(context, provider, ctrl);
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
                              icon: Icons.note_add_rounded,
                              label: 'メモ',
                              color: const Color(0xFF43B97F),
                              onTap: () => _showMemoCreateDialog(context, provider, ctrl),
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
                                provider.addNodeAtCenter(center - const Offset(70, 21));
                              },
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
          // 中央表示ボタン（長押しで基準ノード選択）
          GestureDetector(
            onLongPress: () => _showCenterTargetPicker(context, provider),
            child: IconButton(
              icon: Icon(Icons.center_focus_strong,
                  color: _centerTargetNodeId != null
                      ? const Color(0xFF4FC3F7)
                      : Colors.white70),
              onPressed: _centerOnRoot,
            ),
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
            onPressed: () =>
                setState(() => _lockV = !_lockV),
          ),
          IconButton(
            icon: Icon(Icons.zoom_in_rounded,
                color: _lockScale
                    ? const Color(0xFF4FC3F7)
                    : Colors.white30),
            tooltip: '拡大率固定',
            onPressed: () =>
                setState(() => _lockScale = !_lockScale),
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
          // ─── フォントサイズ設定 ───
          const Divider(color: Colors.white10, height: 1),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('デフォルト文字サイズ',
                    style: TextStyle(color: Colors.white54, fontSize: 11,
                        fontWeight: FontWeight.w600)),
                const SizedBox(height: 6),
                Row(children: [
                  const Text('タイトル', style: TextStyle(
                      color: Colors.white38, fontSize: 10)),
                  Expanded(
                    child: Slider(
                      value: provider.defaultTitleFontSize,
                      min: 8, max: 28,
                      activeColor: const Color(0xFF4FC3F7),
                      inactiveColor: Colors.white12,
                      onChanged: (v) =>
                          provider.setDefaultTitleFontSize(v),
                    ),
                  ),
                  Text('${provider.defaultTitleFontSize.round()}',
                      style: const TextStyle(
                          color: Colors.white38, fontSize: 10)),
                ]),
                Row(children: [
                  const Text('メモ　　', style: TextStyle(
                      color: Colors.white38, fontSize: 10)),
                  Expanded(
                    child: Slider(
                      value: provider.defaultMemoFontSize,
                      min: 6, max: 22,
                      activeColor: const Color(0xFF43B97F),
                      inactiveColor: Colors.white12,
                      onChanged: (v) =>
                          provider.setDefaultMemoFontSize(v),
                    ),
                  ),
                  Text('${provider.defaultMemoFontSize.round()}',
                      style: const TextStyle(
                          color: Colors.white38, fontSize: 10)),
                ]),
              ],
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
                    onTap: isRangeMode ? null : _resetInteractionState,
                    child: const SizedBox.expand(),
                  ),
                ),

                RepaintBoundary(
                  child: CustomPaint(
                    size: Size(canvasSize, canvasSize),
                    painter: _GridPainter(),
                  ),
                ),
                CustomPaint(
                  size: Size(canvasSize, canvasSize),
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
                                if (_playlistLoadMoreInfo.containsKey(node.id)) {
                                  _handleLoadMoreNodeTap(node.id, provider);
                                  return;
                                }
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
                        ? () => _openNodeLink(node)
                        : null,
                    onAttachmentTap: (node.attachmentPath ?? '').isNotEmpty
                        ? () => _openAttachment(node.attachmentPath!)
                        : null,
                    defaultTitleFontSize: provider.defaultTitleFontSize,
                    defaultMemoFontSize: provider.defaultMemoFontSize,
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
          );
          },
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

  // ─── FAB — 廃止: _buildBottomToolBar に統合 ─────────────────────────────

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

  // ─── ファイル添付（jpg, png, pdf） ──────────────────────────────────────────

  Future<void> _pickAndAttachFile(BuildContext ctx, MindMapProvider provider,
      TransformationController ctrl) async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['jpg', 'jpeg', 'png', 'pdf'],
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

    provider.addNodeAtCenter(center - const Offset(70, 21));
    final nodeId = provider.selectedNodeId;
    if (nodeId != null) {
      // 画像の場合はタイトルをファイル名にしない（「新しいノード」のまま）
      if (!isImage) {
        provider.updateNodeTitle(nodeId, file.name);
      }
      provider.updateNodeAttachment(nodeId, destPath, file.name);
      if (isImage) {
        // 画像の場合、幅を広めに設定
        provider.updateNodeSize(nodeId, 180, 42);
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
      type: FileType.custom,
      allowedExtensions: ['jpg', 'jpeg', 'png', 'pdf'],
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

    provider.updateNodeAttachment(nodeId, destPath, file.name);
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

// ─── Overlay: 上にボタン、下にカラー＋サイズ ─────────────────────────────────

class _ActionOverlay extends StatefulWidget {
  final Offset screenTopPos;
  final Offset screenBottomPos;
  final VoidCallback onClose, onEdit, onMemo, onLink, onDelete, onCollapse, onSearch, onCycleAnchor, onAttach;
  final void Function(Color) onColor;
  final void Function(double w, double h) onSizeChanged;
  final Color nodeColor;
  final double nodeWidth, nodeHeight;
  final NodeAnchorMode anchorMode;
  final bool hasChildren, isCollapsed;
  const _ActionOverlay({
    required this.screenTopPos, required this.screenBottomPos,
    required this.onClose, required this.onEdit, required this.onMemo,
    required this.onLink, required this.onDelete, required this.onColor,
    required this.onCollapse, required this.onSizeChanged, required this.onSearch,
    required this.onCycleAnchor, required this.onAttach, required this.anchorMode,
    required this.nodeColor, required this.nodeWidth, required this.nodeHeight,
    required this.hasChildren, required this.isCollapsed,
  });
  @override
  State<_ActionOverlay> createState() => _ActionOverlayState();
}

class _ActionOverlayState extends State<_ActionOverlay>
    with SingleTickerProviderStateMixin {
  late AnimationController _anim;
  late Animation<double> _scale;
  late double _w, _h;

  static const _colors = [
    Color(0xFF6C63FF), Color(0xFF43B97F), Color(0xFFFF6B6B),
    Color(0xFFFFB347), Color(0xFF4FC3F7), Color(0xFFBA68C8),
    Color(0xFFE53935), Color(0xFF00897B),
  ];

  @override
  void initState() {
    super.initState();
    _w = widget.nodeWidth; _h = widget.nodeHeight;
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
    final int count = widget.hasChildren ? 9 : 8;
    final double topBarW = btnSize * count + btnGap * (count - 1) + 24;
    const double bottomBarW = 220.0;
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
      _Btn(icon: Icons.note_rounded, label: 'メモ', color: const Color(0xFF43B97F), size: btnSize, onTap: widget.onMemo),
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
      // ── 下: カラー＋サイズ ──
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
            const SizedBox(height: 8),
            // 横幅
            _sizeRow(Icons.swap_horiz_rounded, '横', _w, 80, 300, const Color(0xFF4FC3F7), (v) {
              setState(() => _w = v); widget.onSizeChanged(_w, _h);
            }),
            // 縦幅
            _sizeRow(Icons.height_rounded, '縦', _h, 36, 200, const Color(0xFF43B97F), (v) {
              setState(() => _h = v); widget.onSizeChanged(_w, _h);
            }),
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
    // Windows / macOS / Linux はボタンを大きく
    final isDesktop = !kIsWeb &&
        (Platform.isWindows || Platform.isMacOS || Platform.isLinux);
    final double btnSize = isDesktop ? 52.0 : 34.0;
    final double iconSize = isDesktop ? 26.0 : 17.0;
    final double fontSize = isDesktop ? 11.0 : 8.0;
    final double radius = isDesktop ? 14.0 : 10.0;

    return GestureDetector(
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: btnSize,
            height: btnSize,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(radius),
              boxShadow: [
                BoxShadow(
                  color: color.withValues(alpha: 0.3),
                  blurRadius: 6,
                  offset: const Offset(0, 2),
                ),
              ],
            ),
            child: Icon(icon, color: Colors.white, size: iconSize),
          ),
          const SizedBox(height: 3),
          Text(label,
              style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.6),
                  fontSize: fontSize,
                  fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }
}


// ─── YouTube 集中モード WebView シート ──────────────────────────────────────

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
    ytm-mobile-topbar-renderer,
    #mobile-topbar,
    header,
    ytm-pivot-bar-renderer,
    .pivot-bar,
    ytm-single-column-watch-next-results-renderer > :not(ytm-item-section-renderer:first-child),
    ytm-comment-section-renderer,
    ytm-comments-entry-point-header-renderer,
    ytm-related-chip-cloud-renderer,
    ytm-watch-next-end-screen-renderer,
    ytm-compact-video-renderer,
    ytm-video-with-context-renderer,
    ytm-rich-section-renderer,
    ytm-slim-video-action-bar-renderer,
    ytm-engagement-panel-section-list-renderer,
    #secondary-inner,
    #below,
    #comments,
    #related,
    #chat,
    #meta,
    #info,
    #owner,
    ytd-watch-next-secondary-results-renderer,
    ytd-comments-header-renderer,
    ytd-item-section-renderer,
    ytd-compact-video-renderer,
    #description,
    #subscribe-button,
    footer,
    ytm-companion-slot,
    ytm-banner-promo-renderer,
    [layout-type="ad"],
    .ytp-ad-player-overlay {
      display: none !important;
      visibility: hidden !important;
      height: 0 !important;
      max-height: 0 !important;
      overflow: hidden !important;
    }
    body { background: #000 !important; }
    ytm-app { background: #000 !important; }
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
    _currentVideoId = _extractVideoIdFromUrl(url);

    _wvController = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..setUserAgent(
          'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36')
      ..addJavaScriptChannel('FlutterPosition',
          onMessageReceived: (msg) {
        // 再生位置を受信して保存
        final sec = double.tryParse(msg.message);
        if (sec != null && _currentVideoId != null && mounted) {
          context.read<MindMapProvider>()
              .saveVideoPosition(_currentVideoId!, sec);
        }
      })
      ..addJavaScriptChannel('FlutterEnded',
          onMessageReceived: (_) {
        // 動画終了 → 次の動画へ
        if (_playlistIndex < _playlist.length - 1) {
          setState(() {
            _playlistIndex++;
            _loading = true;
          });
          _loadUrl(_playlist[_playlistIndex]);
          _wvController.loadRequest(Uri.parse(_playlist[_playlistIndex]));
        }
      })
      ..setNavigationDelegate(NavigationDelegate(
        onPageFinished: (url) {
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
      ))
      ..loadRequest(Uri.parse(url));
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
        function setRate() {
          try {
            var v = document.querySelector("video");
            if (v) { v.playbackRate = $_playbackRate; }
          } catch(e) {}
        }
        setRate();
        setTimeout(setRate, 500);
        setTimeout(setRate, 1500);
        setTimeout(setRate, 3000);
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
                            max: 4.0,
                            divisions: 12,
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
  final String url;
  final String playlistId;
  final void Function(List<String> videoIds, List<String> titles) onResults;
  const _PlaylistExtractSheet({
    required this.url,
    required this.playlistId,
    required this.onResults,
  });
  @override
  State<_PlaylistExtractSheet> createState() => _PlaylistExtractSheetState();
}

class _PlaylistExtractSheetState extends State<_PlaylistExtractSheet> {
  late final WebViewController _controller;
  bool _loading = true;
  bool _extracted = false;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..setUserAgent(
          'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36')
      ..addJavaScriptChannel('FlutterPlaylist',
          onMessageReceived: (msg) {
        if (_extracted) return;
        _extracted = true;
        try {
          final parts = msg.message.split('|||');
          final ids = <String>[];
          final titles = <String>[];
          for (final p in parts) {
            final kv = p.split(':::');
            if (kv.length == 2 && kv[0].isNotEmpty) {
              ids.add(kv[0]);
              titles.add(kv[1].isEmpty ? 'Video' : kv[1]);
            }
          }
          if (ids.isNotEmpty) {
            widget.onResults(ids, titles);
            if (mounted) Navigator.pop(context);
          }
        } catch (_) {}
      })
      ..setNavigationDelegate(NavigationDelegate(
        onPageFinished: (_) {
          if (mounted) setState(() => _loading = false);
          // スクロールして全動画を読み込ませてから抽出
          Future.delayed(const Duration(seconds: 2), _scrollAndExtract);
        },
      ))
      ..loadRequest(Uri.parse(widget.url));
  }

  void _scrollAndExtract() {
    // 複数回スクロールして全カードを読み込む
    _controller.runJavaScript('window.scrollBy(0, 2000);');
    Future.delayed(const Duration(seconds: 1), () {
      _controller.runJavaScript('window.scrollBy(0, 2000);');
      Future.delayed(const Duration(seconds: 1), () {
        _controller.runJavaScript('window.scrollBy(0, 3000);');
        Future.delayed(const Duration(seconds: 1), _extractAll);
      });
    });
    // 8秒後に強制抽出
    Future.delayed(const Duration(seconds: 8), () {
      if (!_extracted && mounted) _extractAll();
    });
  }

  void _extractAll() {
    if (_extracted) return;
    _controller.runJavaScript('''
      (function() {
        try {
          var links = document.querySelectorAll('a[href*="/watch?v="]');
          var seen = {};
          var results = [];
          for (var i = 0; i < links.length; i++) {
            var href = links[i].getAttribute('href') || '';
            // 「すべて再生」ボタン: list= を含むが index= を含まないリンクを除外
            if (href.indexOf('list=') !== -1 && href.indexOf('index=') === -1) continue;
            var m = href.match(/[?&]v=([a-zA-Z0-9_-]{11})/);
            if (!m || seen[m[1]]) continue;
            seen[m[1]] = true;
            var title = '';
            try {
              var p = links[i].closest('ytm-playlist-video-renderer, ytm-compact-video-renderer, ytm-video-with-context-renderer, ytd-playlist-video-renderer');
              if (p) {
                var h3 = p.querySelector('h3, .title, [aria-label], .video-title');
                if (h3) title = (h3.textContent || h3.getAttribute('aria-label') || '').trim();
              }
              if (!title) title = (links[i].getAttribute('aria-label') || links[i].textContent || '').trim();
            } catch(e) {}
            results.push(m[1] + ':::' + title.substring(0, 55));
          }
          if (results.length > 0) {
            FlutterPlaylist.postMessage(results.join('|||'));
          }
        } catch(e) {}
      })();
    ''');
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
              child: const Icon(Icons.playlist_play_rounded,
                  color: Colors.white, size: 16),
            ),
            const SizedBox(width: 8),
            const Expanded(
                child: Text('プレイリストを展開中...',
                    style: TextStyle(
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
    // 小グリッド（薄い）
    final paintSmall = Paint()
      ..color = Colors.white.withValues(alpha: 0.04)
      ..strokeWidth = 0.5;
    const smallStep = 40.0;
    for (double x = 0; x <= size.width; x += smallStep) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paintSmall);
    }
    for (double y = 0; y <= size.height; y += smallStep) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paintSmall);
    }
    // 大グリッド（メイン）
    final paint = Paint()
      ..color = Colors.white.withValues(alpha: 0.09)
      ..strokeWidth = 1;
    const step = 80.0;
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
