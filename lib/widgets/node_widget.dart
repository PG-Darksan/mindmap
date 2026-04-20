import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models/mind_map_node.dart';

/// ドラッグ中のスナップ先情報
class SnapTarget {
  final String nodeId;
  final AnchorDirection fromAnchor; // ドラッグ元のアンカー
  final AnchorDirection toAnchor;   // スナップ先のアンカー

  const SnapTarget({
    required this.nodeId,
    required this.fromAnchor,
    required this.toAnchor,
  });
}

class NodeWidget extends StatefulWidget {
  final MindMapNode node;
  final bool isSelected;
  /// 検索ヒット（黄枠）
  final bool isSearchHit;
  /// 現在フォーカス中の検索結果（明るい黄色 + 強めグロー）
  final bool isCurrentSearchResult;
  final Offset? positionOverride;
  final bool forceDragging;

  final VoidCallback onTap;
  final VoidCallback? onDoubleTap;

  /// 長押し開始（グローバル座標）
  final void Function(Offset globalPosition)? onLongPressStart;

  /// 長押しドラッグ中（グローバル座標）
  final void Function(Offset globalPosition)? onLongPressMoveUpdate;

  /// 長押しドラッグ終了
  final VoidCallback? onLongPressEnd;

  /// YouTubeサムネイルがタップされたときのコールバック
  final VoidCallback? onThumbnailTap;

  /// 添付ファイルがタップされたときのコールバック
  final VoidCallback? onAttachmentTap;

  /// PC版右クリック時のコールバック（グローバル座標）
  final void Function(Offset globalPosition)? onRightClick;

  /// スナップ先として光っているアンカー方向 (null = 光らない)
  final AnchorDirection? highlightAnchor;

  /// ドラッグ中に表示するスナップラベル
  final SnapTarget? currentSnap;

  /// デフォルト文字サイズ（サイドバーで設定）
  final double defaultTitleFontSize;
  final double defaultMemoFontSize;

  /// アップロード/ダウンロード進捗（null=転送なし, 0.0〜1.0）
  final double? uploadProgress;

  /// ノードサイズ変更コールバック（エッジドラッグ用）
  /// dx, dy は位置移動量（左/上からリサイズ時に使用）
  final void Function(double width, double height, double dx, double dy)? onSizeChanged;

  /// リサイズハンドルの表示 (通常は選択中のみ)
  final bool showResizeHandles;

  const NodeWidget({
    required super.key,
    required this.node,
    required this.isSelected,
    this.isSearchHit = false,
    this.isCurrentSearchResult = false,
    this.positionOverride,
    this.forceDragging = false,
    required this.onTap,
    this.onDoubleTap,
    this.onLongPressStart,
    this.onLongPressMoveUpdate,
    this.onLongPressEnd,
    this.onThumbnailTap,
    this.onAttachmentTap,
    this.onRightClick,
    this.highlightAnchor,
    this.currentSnap,
    this.defaultTitleFontSize = 15.0,
    this.defaultMemoFontSize = 12.0,
    this.uploadProgress,
    this.onSizeChanged,
    this.showResizeHandles = false,
  });

  static String? extractVideoId(String url) {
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

  /// mp4/動画URLかどうか判定
  static bool isMp4Url(String url) {
    final lower = url.toLowerCase();
    return lower.endsWith('.mp4') ||
        lower.endsWith('.m4v') ||
        lower.endsWith('.mov') ||
        lower.contains('.mp4?') ||
        lower.contains('/mp4/');
  }

  static String thumbnailUrl(String v) =>
      'https://img.youtube.com/vi/$v/hqdefault.jpg';

  @override
  State<NodeWidget> createState() => _NodeWidgetState();
}

class _NodeWidgetState extends State<NodeWidget> {
  Offset get _displayPos => widget.positionOverride ?? widget.node.position;
  bool get _dragging => widget.forceDragging;

  // デスクトップ判定
  static bool get _isDesktop =>
      !kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

  // デスクトップ用ドラッグ状態
  bool _panDragActive = false;

  // リサイズドラッグ状態
  bool _resizing = false;
  double _resizeStartW = 0;
  double _resizeStartH = 0;
  Offset _resizeDragStart = Offset.zero;
  // 累積posDx/Dy: onSizeChangedに渡す位置オフセットは
  // 「前フレームからの増分」でなければ呼び出し側で多重加算されてしまうため、
  // 各ドラッグ開始時にリセットして増分を計算する。
  double _accumPosDx = 0;
  double _accumPosDy = 0;

  void _emitResize(double w, double h, double posDx, double posDy) {
    final incDx = posDx - _accumPosDx;
    final incDy = posDy - _accumPosDy;
    _accumPosDx = posDx;
    _accumPosDy = posDy;
    widget.onSizeChanged!(w, h, incDx, incDy);
  }

  // ── ダブルタップを自前検出 ──
  DateTime _lastTapTime = DateTime(0);
  static const _doubleTapWindow = Duration(milliseconds: 300);

  void _handleTap() {
    final now = DateTime.now();
    final diff = now.difference(_lastTapTime);
    _lastTapTime = now;

    if (diff <= _doubleTapWindow && widget.onDoubleTap != null) {
      _lastTapTime = DateTime(0);
      widget.onDoubleTap!();
    } else {
      widget.onTap();
    }
  }

  @override
  Widget build(BuildContext context) {
    final node = widget.node;
    final videoId = (node.youtubeUrl ?? '').isNotEmpty
        ? NodeWidget.extractVideoId(node.youtubeUrl!)
        : null;
    final isMp4 = (node.youtubeUrl ?? '').isNotEmpty && videoId == null
        ? NodeWidget.isMp4Url(node.youtubeUrl!)
        : false;
    final linkUrl = (node.linkUrl ?? '').isNotEmpty ? node.linkUrl! : null;
    final hasAnyLink = videoId != null || linkUrl != null || isMp4;
    final hasMemo = (node.memoText ?? '').isNotEmpty;
    final hasAttachment = (node.attachmentPath ?? '').isNotEmpty;
    final attachExt = hasAttachment
        ? node.attachmentPath!.split('.').last.toLowerCase()
        : '';
    final isImageAttach = attachExt == 'jpg' || attachExt == 'jpeg' || attachExt == 'png';

    final double nw = node.width;
    // YouTubeサムネイル高さ: 16:9比率
    final double thumbH = (videoId != null || isMp4) ? nw * 9 / 16 : 0;
    final double linkBarH = (linkUrl != null && videoId == null && !isMp4) ? 28.0 : 0;
    final double attachH = hasAttachment
        ? (isImageAttach ? nw * 0.6 : 36.0)
        : 0;

    // フォントサイズ: ノード個別設定があればそれを優先、なければグローバルデフォルト
    // ノードの大きさに関わらず文字サイズは固定
    final double titleFontSize = (node.titleFontSize ?? widget.defaultTitleFontSize).clamp(8.0, 28.0);
    final double memoFontSize = (node.memoFontSize ?? widget.defaultMemoFontSize).clamp(6.0, 22.0);

    // メモ全文表示のための推定高さ
    double memoExtraH = 0;
    if (hasMemo) {
      final memoLines = (node.memoText!.length / (nw / memoFontSize * 1.2))
          .ceil()
          .clamp(1, 20);
      memoExtraH = memoLines * (memoFontSize + 3);
    }

    final double bodyH = node.height + memoExtraH;
    final double totalH = bodyH + thumbH + linkBarH + attachH;
    final bool active = widget.isSelected || _dragging;
    final bool hasHighlight = widget.highlightAnchor != null;
    final bool isSearchCurrent = widget.isCurrentSearchResult;
    final bool isSearchHit = widget.isSearchHit && !isSearchCurrent;

    return Positioned(
      left: _displayPos.dx,
      top: _displayPos.dy,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          AnimatedContainer(
            duration: const Duration(milliseconds: 80),
            width: nw,
            constraints: BoxConstraints(minHeight: totalH),
            decoration: BoxDecoration(
              color: node.color,
              borderRadius: BorderRadius.circular(18),
              boxShadow: [
                BoxShadow(
                  color: isSearchCurrent
                      ? Colors.yellow.withValues(alpha: 0.85)
                      : isSearchHit
                          ? Colors.amber.withValues(alpha: 0.55)
                          : hasHighlight
                              ? Colors.white.withValues(alpha: 0.6)
                              : node.color
                                  .withValues(alpha: _dragging ? 0.75 : 0.4),
                  blurRadius: isSearchCurrent
                      ? 32
                      : isSearchHit
                          ? 20
                          : hasHighlight
                              ? 28
                              : (_dragging ? 22 : (active ? 18 : 8)),
                  spreadRadius: isSearchCurrent
                      ? 10
                      : isSearchHit
                          ? 5
                          : hasHighlight
                              ? 8
                              : (_dragging ? 5 : (active ? 4 : 1)),
                  offset:
                      _dragging ? const Offset(0, 10) : const Offset(0, 4),
                ),
              ],
              border: isSearchCurrent
                  ? Border.all(color: Colors.yellow, width: 3.0)
                  : isSearchHit
                      ? Border.all(color: Colors.amber, width: 2.0)
                      : hasHighlight
                          ? Border.all(color: Colors.white, width: 2.5)
                          : widget.forceDragging
                              ? Border.all(color: Colors.orangeAccent, width: 2.5)
                              : active
                                  ? Border.all(color: Colors.white, width: 2.5)
                                  : Border.all(color: Colors.transparent, width: 2.5),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // ─── テキスト部分 ──────────────────────────────────
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _handleTap,
                    onSecondaryTapUp: _isDesktop
                        ? (details) => widget.onRightClick
                            ?.call(details.globalPosition)
                        : null,
                    onLongPressStart: (details) {
                      HapticFeedback.mediumImpact();
                      widget.onLongPressStart?.call(details.globalPosition);
                    },
                    onLongPressMoveUpdate: (details) {
                      widget.onLongPressMoveUpdate
                          ?.call(details.globalPosition);
                    },
                    onLongPressEnd: (_) {
                      widget.onLongPressEnd?.call();
                    },
                    onLongPressCancel: () {
                      widget.onLongPressEnd?.call();
                    },
                    // ── デスクトップ: マウスドラッグで即座に移動 ──
                    onPanStart: _isDesktop
                        ? (details) {
                            _panDragActive = true;
                            widget.onLongPressStart
                                ?.call(details.globalPosition);
                          }
                        : null,
                    onPanUpdate: _isDesktop
                        ? (details) {
                            if (_panDragActive) {
                              widget.onLongPressMoveUpdate
                                  ?.call(details.globalPosition);
                            }
                          }
                        : null,
                    onPanEnd: _isDesktop
                        ? (_) {
                            if (_panDragActive) {
                              _panDragActive = false;
                              widget.onLongPressEnd?.call();
                            }
                          }
                        : null,
                    onPanCancel: _isDesktop
                        ? () {
                            if (_panDragActive) {
                              _panDragActive = false;
                              widget.onLongPressEnd?.call();
                            }
                          }
                        : null,
                    child: Container(
                      width: nw,
                      constraints: BoxConstraints(minHeight: node.height),
                      alignment: Alignment.center,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 8),
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          SizedBox(
                            width: nw - 20,
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                Text(
                                  node.title,
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: titleFontSize,
                                    fontWeight: FontWeight.w700,
                                  ),
                                  textAlign: TextAlign.center,
                                  maxLines: node.titleMaxLines,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                if (hasMemo)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 4),
                                    child: Text(
                                      node.memoText!,
                                      style: TextStyle(
                                        color: Colors.white
                                            .withValues(alpha: 0.75),
                                        fontSize: memoFontSize,
                                        height: 1.3,
                                      ),
                                      textAlign: TextAlign.center,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          if (hasAnyLink)
                            Positioned(
                              right: 0,
                              top: 0,
                              child: Container(
                                width: 14,
                                height: 14,
                                decoration: BoxDecoration(
                                  color:
                                      Colors.white.withValues(alpha: 0.25),
                                  shape: BoxShape.circle,
                                ),
                                child: Icon(
                                    videoId != null
                                        ? Icons.play_circle_outline
                                        : Icons.link_rounded,
                                    size: 10,
                                    color: Colors.white),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),

                  // ─── YouTubeサムネイル / mp4サムネイル ──────────────────
                  if (videoId != null || isMp4)
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => widget.onThumbnailTap?.call(),
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          SizedBox(
                            width: nw,
                            height: thumbH,
                            child: videoId != null
                                ? Image.network(
                                    NodeWidget.thumbnailUrl(videoId),
                                    fit: BoxFit.cover,
                                    errorBuilder: (_, __, ___) => Container(
                                      color: Colors.black87,
                                      child: const Icon(
                                          Icons.play_circle_outline,
                                          color: Colors.white38,
                                          size: 32),
                                    ),
                                  )
                                : (node.videoThumbnailPath ?? '').isNotEmpty
                                    ? Image.file(
                                        File(node.videoThumbnailPath!),
                                        fit: BoxFit.cover,
                                        errorBuilder: (_, __, ___) => _Mp4Placeholder(
                                          url: node.youtubeUrl!,
                                          thumbH: thumbH,
                                          nw: nw,
                                        ),
                                      )
                                    : _Mp4Placeholder(
                                        url: node.youtubeUrl!,
                                        thumbH: thumbH,
                                        nw: nw,
                                      ),
                          ),
                          // 再生ボタンオーバーレイ
                          Container(
                            width: 40,
                            height: 40,
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.55),
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(Icons.play_arrow_rounded,
                                color: Colors.white, size: 26),
                          ),
                        ],
                      ),
                    ),

                  // ─── ハイパーリンクバー ────────────────────────────
                  if (linkUrl != null && videoId == null && !isMp4)
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => widget.onThumbnailTap?.call(),
                      child: Container(
                        width: nw,
                        height: linkBarH,
                        decoration: const BoxDecoration(
                          color: Color(0xFFF5F5F5),
                          borderRadius: BorderRadius.vertical(
                              bottom: Radius.circular(18)),
                        ),
                        padding:
                            const EdgeInsets.symmetric(horizontal: 8),
                        child: Row(children: [
                          const Icon(Icons.open_in_new_rounded,
                              size: 12, color: Color(0xFF1976D2)),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Text(
                              Uri.tryParse(linkUrl)?.host ?? linkUrl,
                              style: const TextStyle(
                                color: Color(0xFF1976D2),
                                fontSize: 10,
                                fontWeight: FontWeight.w600,
                                decoration: TextDecoration.underline,
                                decorationColor: Color(0xFF1976D2),
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ]),
                      ),
                    ),

                  // ─── 添付ファイル表示 ──────────────────────────────
                  if (hasAttachment)
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => widget.onAttachmentTap?.call(),
                      child: isImageAttach
                          ? SizedBox(
                              width: nw,
                              height: attachH,
                              child: ClipRRect(
                                borderRadius: const BorderRadius.vertical(
                                    bottom: Radius.circular(18)),
                                child: Image.file(
                                  File(node.attachmentPath!),
                                  fit: BoxFit.cover,
                                  errorBuilder: (_, __, ___) => Container(
                                    color: Colors.black54,
                                    child: const Icon(
                                        Icons.broken_image_outlined,
                                        color: Colors.white38),
                                  ),
                                ),
                              ),
                            )
                          : Container(
                              width: nw,
                              height: attachH,
                              decoration: const BoxDecoration(
                                color: Color(0xFFE8EAF6),
                                borderRadius: BorderRadius.vertical(
                                    bottom: Radius.circular(18)),
                              ),
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 8),
                              child: Row(children: [
                                const Icon(Icons.picture_as_pdf_rounded,
                                    size: 16, color: Color(0xFFE53935)),
                                const SizedBox(width: 4),
                                Expanded(
                                  child: Text(
                                    node.attachmentName ?? 'PDF',
                                    style: const TextStyle(
                                      color: Color(0xFF37474F),
                                      fontSize: 10,
                                      fontWeight: FontWeight.w600,
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                const Icon(Icons.open_in_new_rounded,
                                    size: 10, color: Color(0xFF78909C)),
                              ]),
                            ),
                    ),
                ],
              ),
            ),
          ),

          // ─── アンカードット ─────────────────────────────────────
          if (hasHighlight)
            _buildAnchorDot(widget.highlightAnchor!, nw, totalH),

          // ─── 折りたたみバッジ ──────────────────────────────────
          if (node.collapsed)
            Positioned(
              right: -6,
              bottom: -6,
              child: IgnorePointer(
                child: Container(
                  width: 20,
                  height: 20,
                  decoration: BoxDecoration(
                    color: const Color(0xFF7E57C2),
                    shape: BoxShape.circle,
                    border:
                        Border.all(color: Colors.white, width: 1.5),
                  ),
                  child: const Icon(Icons.more_horiz,
                      size: 12, color: Colors.white),
                ),
              ),
            ),

          // ─── スナップラベル ─────────────────────────────────────
          if (_dragging && widget.currentSnap != null)
            Positioned(
              top: -30,
              left: 0,
              right: 0,
              child: IgnorePointer(
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: const Color(0xFF43B97F),
                      borderRadius: BorderRadius.circular(10),
                      boxShadow: [
                        BoxShadow(
                            color:
                                Colors.black.withValues(alpha: 0.4),
                            blurRadius: 8)
                      ],
                    ),
                    child: const Text('接続',
                        style: TextStyle(
                            color: Colors.white,
                            fontSize: 11,
                            fontWeight: FontWeight.w700)),
                  ),
                ),
              ),
            ),

          // ─── アップロード/ダウンロード進捗オーバーレイ ─────────────
          if (widget.uploadProgress != null)
            Positioned.fill(
              child: IgnorePointer(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(18),
                  child: Container(
                    color: Colors.black.withValues(alpha: 0.55),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        SizedBox(
                          width: nw * 0.6,
                          child: LinearProgressIndicator(
                            value: widget.uploadProgress!,
                            backgroundColor: Colors.white24,
                            valueColor: const AlwaysStoppedAnimation<Color>(
                                Color(0xFF4FC3F7)),
                            minHeight: 6,
                            borderRadius: BorderRadius.circular(3),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '${(widget.uploadProgress! * 100).toInt()}%',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),

          // ─── リサイズハンドル（選択時のみ表示） ─────────────
          if (widget.showResizeHandles && widget.onSizeChanged != null) ...[
            // ── 辺ハンドル（4辺） ──
            // 右
            _buildEdgeHandle(
              right: -4, top: totalH * 0.25,
              width: 8, height: totalH * 0.5,
              cursor: SystemMouseCursors.resizeLeftRight,
              onDrag: (dx, dy) => _emitResize(
                (_resizeStartW + dx).clamp(80.0, 300.0), _resizeStartH, 0, 0),
            ),
            // 左
            _buildEdgeHandle(
              left: -4, top: totalH * 0.25,
              width: 8, height: totalH * 0.5,
              cursor: SystemMouseCursors.resizeLeftRight,
              onDrag: (dx, dy) {
                final newW = (_resizeStartW - dx).clamp(80.0, 300.0);
                final posDx = _resizeStartW - newW;
                _emitResize(newW, _resizeStartH, posDx, 0);
              },
            ),
            // 下
            _buildEdgeHandle(
              bottom: -4, left: nw * 0.25,
              width: nw * 0.5, height: 8,
              cursor: SystemMouseCursors.resizeUpDown,
              onDrag: (dx, dy) => _emitResize(
                _resizeStartW, (_resizeStartH + dy).clamp(36.0, 200.0), 0, 0),
            ),
            // 上
            _buildEdgeHandle(
              top: -4, left: nw * 0.25,
              width: nw * 0.5, height: 8,
              cursor: SystemMouseCursors.resizeUpDown,
              onDrag: (dx, dy) {
                final newH = (_resizeStartH - dy).clamp(36.0, 200.0);
                final posDy = _resizeStartH - newH;
                _emitResize(_resizeStartW, newH, 0, posDy);
              },
            ),
            // ── コーナーハンドル（4隅） ──
            // 右下
            _buildCornerHandle(right: -5, bottom: -5,
              cursor: SystemMouseCursors.resizeDownRight,
              onDrag: (dx, dy) => _emitResize(
                (_resizeStartW + dx).clamp(80.0, 300.0),
                (_resizeStartH + dy).clamp(36.0, 200.0), 0, 0),
            ),
            // 左下
            _buildCornerHandle(left: -5, bottom: -5,
              cursor: SystemMouseCursors.resizeDownLeft,
              onDrag: (dx, dy) {
                final newW = (_resizeStartW - dx).clamp(80.0, 300.0);
                _emitResize(newW,
                  (_resizeStartH + dy).clamp(36.0, 200.0),
                  _resizeStartW - newW, 0);
              },
            ),
            // 右上
            _buildCornerHandle(right: -5, top: -5,
              cursor: SystemMouseCursors.resizeUpRight,
              onDrag: (dx, dy) {
                final newH = (_resizeStartH - dy).clamp(36.0, 200.0);
                _emitResize(
                  (_resizeStartW + dx).clamp(80.0, 300.0), newH,
                  0, _resizeStartH - newH);
              },
            ),
            // 左上
            _buildCornerHandle(left: -5, top: -5,
              cursor: SystemMouseCursors.resizeUpLeft,
              onDrag: (dx, dy) {
                final newW = (_resizeStartW - dx).clamp(80.0, 300.0);
                final newH = (_resizeStartH - dy).clamp(36.0, 200.0);
                _emitResize(newW, newH,
                  _resizeStartW - newW, _resizeStartH - newH);
              },
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildAnchorDot(AnchorDirection dir, double nw, double totalH) {
    const double dotSize = 12.0;
    double? left, top;
    switch (dir) {
      case AnchorDirection.north:
        left = nw / 2 - dotSize / 2;
        top = -dotSize / 2;
        break;
      case AnchorDirection.south:
        left = nw / 2 - dotSize / 2;
        top = totalH - dotSize / 2;
        break;
      case AnchorDirection.east:
        left = nw - dotSize / 2;
        top = totalH / 2 - dotSize / 2;
        break;
      case AnchorDirection.west:
        left = -dotSize / 2;
        top = totalH / 2 - dotSize / 2;
        break;
      case AnchorDirection.northEast:
        left = nw - dotSize / 2;
        top = -dotSize / 2;
        break;
      case AnchorDirection.northWest:
        left = -dotSize / 2;
        top = -dotSize / 2;
        break;
      case AnchorDirection.southEast:
        left = nw - dotSize / 2;
        top = totalH - dotSize / 2;
        break;
      case AnchorDirection.southWest:
        left = -dotSize / 2;
        top = totalH - dotSize / 2;
        break;
    }
    return Positioned(
      left: left,
      top: top,
      child: IgnorePointer(
        child: Container(
          width: dotSize,
          height: dotSize,
          decoration: BoxDecoration(
            color: const Color(0xFF43B97F),
            shape: BoxShape.circle,
            border: Border.all(color: Colors.white, width: 1.5),
            boxShadow: [
              BoxShadow(
                  color: const Color(0xFF43B97F).withValues(alpha: 0.5),
                  blurRadius: 6,
                  spreadRadius: 1)
            ],
          ),
        ),
      ),
    );
  }

  // ── リサイズハンドルビルダー ──

  Widget _buildEdgeHandle({
    double? left, double? right, double? top, double? bottom,
    required double width, required double height,
    required MouseCursor cursor,
    required void Function(double dx, double dy) onDrag,
  }) {
    return Positioned(
      left: left, right: right, top: top, bottom: bottom,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanStart: (d) {
          _resizing = true;
          _resizeStartW = widget.node.width;
          _resizeStartH = widget.node.height;
          _resizeDragStart = d.globalPosition;
          _accumPosDx = 0;
          _accumPosDy = 0;
        },
        onPanUpdate: (d) {
          if (!_resizing) return;
          final dx = d.globalPosition.dx - _resizeDragStart.dx;
          final dy = d.globalPosition.dy - _resizeDragStart.dy;
          onDrag(dx, dy);
        },
        onPanEnd: (_) => _resizing = false,
        child: MouseRegion(
          cursor: cursor,
          child: Container(
            width: width, height: height,
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(3),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCornerHandle({
    double? left, double? right, double? top, double? bottom,
    required MouseCursor cursor,
    required void Function(double dx, double dy) onDrag,
  }) {
    return Positioned(
      left: left, right: right, top: top, bottom: bottom,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanStart: (d) {
          _resizing = true;
          _resizeStartW = widget.node.width;
          _resizeStartH = widget.node.height;
          _resizeDragStart = d.globalPosition;
          _accumPosDx = 0;
          _accumPosDy = 0;
        },
        onPanUpdate: (d) {
          if (!_resizing) return;
          final dx = d.globalPosition.dx - _resizeDragStart.dx;
          final dy = d.globalPosition.dy - _resizeDragStart.dy;
          onDrag(dx, dy);
        },
        onPanEnd: (_) => _resizing = false,
        child: MouseRegion(
          cursor: cursor,
          child: Container(
            width: 12, height: 12,
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.7),
              borderRadius: BorderRadius.circular(3),
              border: Border.all(color: const Color(0xFF6C63FF), width: 1.5),
            ),
          ),
        ),
      ),
    );
  }
}

class _PlayBtn extends StatelessWidget {
  const _PlayBtn();
  @override
  Widget build(BuildContext context) {
    return Container(
      width: 36,
      height: 36,
      decoration: BoxDecoration(
          color: Colors.red.withValues(alpha: 0.9), shape: BoxShape.circle),
      child:
          const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 22),
    );
  }
}

/// mp4動画のプレースホルダー表示（サムネイルが無い場合に使用）
class _Mp4Placeholder extends StatelessWidget {
  final String url;
  final double thumbH;
  final double nw;
  const _Mp4Placeholder({
    required this.url,
    required this.thumbH,
    required this.nw,
  });
  @override
  Widget build(BuildContext context) {
    return Container(
      color: const Color(0xFF1A1A2E),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            url.startsWith('http')
                ? Icons.video_library_rounded
                : Icons.video_file_rounded,
            color: const Color(0xFF4FC3F7),
            size: thumbH * 0.35,
          ),
          const SizedBox(height: 4),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Text(
              url.split('/').last.split('\\').last,
              style: TextStyle(
                  color: Colors.white54,
                  fontSize: (nw * 0.06).clamp(8.0, 11.0)),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}
