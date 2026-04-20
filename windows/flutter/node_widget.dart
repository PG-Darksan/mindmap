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

  /// スナップ先として光っているアンカー方向 (null = 光らない)
  final AnchorDirection? highlightAnchor;

  /// ドラッグ中に表示するスナップラベル
  final SnapTarget? currentSnap;

  /// デフォルト文字サイズ（サイドバーで設定）
  final double defaultTitleFontSize;
  final double defaultMemoFontSize;

  const NodeWidget({
    required super.key,
    required this.node,
    required this.isSelected,
    this.positionOverride,
    this.forceDragging = false,
    required this.onTap,
    this.onDoubleTap,
    this.onLongPressStart,
    this.onLongPressMoveUpdate,
    this.onLongPressEnd,
    this.onThumbnailTap,
    this.onAttachmentTap,
    this.highlightAnchor,
    this.currentSnap,
    this.defaultTitleFontSize = 12.0,
    this.defaultMemoFontSize = 9.0,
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
    final linkUrl = (node.linkUrl ?? '').isNotEmpty ? node.linkUrl! : null;
    final hasAnyLink = videoId != null || linkUrl != null;
    final hasMemo = (node.memoText ?? '').isNotEmpty;
    final hasAttachment = (node.attachmentPath ?? '').isNotEmpty;
    final attachExt = hasAttachment
        ? node.attachmentPath!.split('.').last.toLowerCase()
        : '';
    final isImageAttach = attachExt == 'jpg' || attachExt == 'jpeg' || attachExt == 'png';

    final double nw = node.width;
    final double thumbH = videoId != null ? nw * 9 / 16 : 0;
    final double linkBarH = (linkUrl != null && videoId == null) ? 28.0 : 0;
    final double attachH = hasAttachment
        ? (isImageAttach ? nw * 0.6 : 36.0)
        : 0;

    // フォントサイズ: デフォルト値をベースにノード幅でスケール
    final double scaleFactor = (nw / 140.0).clamp(0.7, 2.0);
    final double titleFontSize = (widget.defaultTitleFontSize * scaleFactor).clamp(8.0, 28.0);
    final double memoFontSize = (widget.defaultMemoFontSize * scaleFactor).clamp(6.0, 22.0);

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
                  color: hasHighlight
                      ? Colors.white.withValues(alpha: 0.6)
                      : node.color
                          .withValues(alpha: _dragging ? 0.75 : 0.4),
                  blurRadius: hasHighlight
                      ? 28
                      : (_dragging ? 22 : (active ? 18 : 8)),
                  spreadRadius: hasHighlight
                      ? 8
                      : (_dragging ? 5 : (active ? 4 : 1)),
                  offset:
                      _dragging ? const Offset(0, 10) : const Offset(0, 4),
                ),
              ],
              border: hasHighlight
                  ? Border.all(color: Colors.white, width: 3)
                  : widget.forceDragging
                      ? Border.all(color: Colors.orangeAccent, width: 2.5)
                      : active
                          ? Border.all(color: Colors.white, width: 2.5)
                          : null,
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
                                  maxLines: 2,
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

                  // ─── YouTubeサムネイル ──────────────────────────────
                  if (videoId != null)
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => widget.onThumbnailTap?.call(),
                      child: Stack(children: [
                        SizedBox(
                          width: nw,
                          height: thumbH,
                          child: Image.network(
                            NodeWidget.thumbnailUrl(videoId),
                            fit: BoxFit.cover,
                            errorBuilder: (_, __, ___) => Container(
                              color: Colors.black54,
                              child: const Icon(
                                  Icons.broken_image_outlined,
                                  color: Colors.white38),
                            ),
                          ),
                        ),
                        Positioned.fill(
                          child: Container(
                            color: Colors.black.withValues(alpha: 0.25),
                            child: const Center(child: _PlayBtn()),
                          ),
                        ),
                      ]),
                    ),

                  // ─── ハイパーリンクバー ────────────────────────────
                  if (linkUrl != null && videoId == null)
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
