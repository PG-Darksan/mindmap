import 'dart:ui';

enum NodeContentType { none, memo, youtube, link, attachment }

/// アンカーモード: 接続可能な方向の数
enum NodeAnchorMode {
  twoWay,   // 左右のみ (east, west)
  fourWay,  // 上下左右 (north, south, east, west)
  eightWay, // 8方向 (上下左右＋斜め)
}

/// ノードの接続方向
enum AnchorDirection {
  north, south, east, west,
  northEast, northWest, southEast, southWest,
}

/// アンカーモードで使用可能な方向のリスト
List<AnchorDirection> anchorsForMode(NodeAnchorMode mode) {
  switch (mode) {
    case NodeAnchorMode.twoWay:
      return [AnchorDirection.east, AnchorDirection.west];
    case NodeAnchorMode.fourWay:
      return [
        AnchorDirection.north, AnchorDirection.south,
        AnchorDirection.east, AnchorDirection.west,
      ];
    case NodeAnchorMode.eightWay:
      return AnchorDirection.values;
  }
}

/// 2ノード間の接続情報
class NodeConnection {
  final String fromId;
  final AnchorDirection fromAnchor;
  final String toId;
  final AnchorDirection toAnchor;
  /// 接続線の太さ（デフォルト2.0）
  final double strokeWidth;
  /// 矢印を表示するか（デフォルト true）
  final bool showArrow;
  /// 矢印先端のサイズ倍率（デフォルト0.5＝表示100%）
  final double arrowHeadScale;

  const NodeConnection({
    required this.fromId,
    required this.fromAnchor,
    required this.toId,
    required this.toAnchor,
    this.strokeWidth = 2.0,
    this.showArrow = true,
    this.arrowHeadScale = 0.5,
  });

  NodeConnection copyWith({
    AnchorDirection? fromAnchor,
    AnchorDirection? toAnchor,
    double? strokeWidth,
    bool? showArrow,
    double? arrowHeadScale,
  }) {
    return NodeConnection(
      fromId: fromId,
      fromAnchor: fromAnchor ?? this.fromAnchor,
      toId: toId,
      toAnchor: toAnchor ?? this.toAnchor,
      strokeWidth: strokeWidth ?? this.strokeWidth,
      showArrow: showArrow ?? this.showArrow,
      arrowHeadScale: arrowHeadScale ?? this.arrowHeadScale,
    );
  }

  Map<String, dynamic> toJson() => {
        'fromId': fromId,
        'fromAnchor': fromAnchor.index,
        'toId': toId,
        'toAnchor': toAnchor.index,
        'strokeWidth': strokeWidth,
        'showArrow': showArrow,
        'arrowHeadScale': arrowHeadScale,
      };

  factory NodeConnection.fromJson(Map<String, dynamic> json) {
    return NodeConnection(
      fromId: json['fromId'] as String,
      fromAnchor: AnchorDirection.values[json['fromAnchor'] as int],
      toId: json['toId'] as String,
      toAnchor: AnchorDirection.values[json['toAnchor'] as int],
      strokeWidth: (json['strokeWidth'] as num?)?.toDouble() ?? 2.0,
      showArrow: json['showArrow'] as bool? ?? true,
      arrowHeadScale: (json['arrowHeadScale'] as num?)?.toDouble() ?? 1.0,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is NodeConnection &&
      fromId == other.fromId &&
      toId == other.toId;

  @override
  int get hashCode => Object.hash(fromId, toId);
}

class MindMapNode {
  final String id;
  String title;
  Offset position;
  NodeContentType contentType;
  String? memoText;
  String? youtubeUrl;
  String? linkUrl;
  Color color;
  double width;
  double height;
  bool collapsed;
  NodeAnchorMode anchorMode;
  /// 添付ファイルパス（jpg, png, pdf）
  String? attachmentPath;
  /// 添付ファイル名
  String? attachmentName;
  /// ノード個別タイトルフォントサイズ（null = グローバルデフォルトを使用）
  double? titleFontSize;
  /// ノード個別メモフォントサイズ（null = グローバルデフォルトを使用）
  double? memoFontSize;
  /// 動画ファイルのFirebase Storage URL（同期用）
  String? videoStorageUrl;
  /// 添付ファイルのFirebase Storage URL（同期用）
  String? attachmentStorageUrl;
  /// mp4動画のサムネイル画像パス
  String? videoThumbnailPath;

  MindMapNode({
    required this.id,
    required this.title,
    required this.position,
    this.contentType = NodeContentType.none,
    this.memoText,
    this.youtubeUrl,
    this.linkUrl,
    Color? color,
    this.width = 160.0,
    this.height = 42.0,
    this.collapsed = false,
    this.anchorMode = NodeAnchorMode.twoWay,
    this.attachmentPath,
    this.attachmentName,
    this.titleFontSize,
    this.memoFontSize,
    this.videoStorageUrl,
    this.attachmentStorageUrl,
    this.videoThumbnailPath,
  }) : color = color ?? const Color(0xFF6C63FF);

  /// タイトルの表示可能な最大行数
  /// node.height が大きいほど多くの行を表示する。最低2行を保証。
  int get titleMaxLines {
    final fs = (titleFontSize ?? 15.0).clamp(8.0, 28.0);
    // height 内のテキスト領域 (上下paddingを引く)
    final available = height - 16.0;
    if (available <= 0) return 2;
    final lines = (available / (fs * 1.2)).floor();
    return lines.clamp(2, 100);
  }

  /// YouTube/リンク/メモを含めた実際の表示高さ
  double get visualHeight {
    double h = height;
    // タイトルの折り返し分の追加高さ（文字サイズはノード幅に連動しない）
    final effectiveTitleFont = (titleFontSize ?? 15.0).clamp(8.0, 28.0);
    // 利用可能なテキスト幅 = width - padding(20) - border(5)
    final textWidth = width - 25.0;
    final maxLines = titleMaxLines;
    if (title.isNotEmpty && textWidth > 0) {
      final hasJapanese = RegExp(r'[\u3000-\u9FFF\uF900-\uFAFF]').hasMatch(title);
      final avgCharWidth = hasJapanese
          ? effectiveTitleFont * 0.95
          : effectiveTitleFont * 0.55;
      final charsPerLine = (textWidth / avgCharWidth).floor().clamp(1, 100);
      // タイトル必要行数: テキスト長 / 1行の文字数。 最大は height で許容できる行数まで。
      final titleLines = (title.length / charsPerLine).ceil().clamp(1, maxLines);
      if (titleLines > 1) {
        final titleTotalH = titleLines * (effectiveTitleFont * 1.2) + 16;
        if (titleTotalH > height) {
          h += titleTotalH - height;
        }
      }
    }
    // メモ全文表示分の追加高さ
    if ((memoText ?? '').isNotEmpty) {
      final effectiveMemoFont = (memoFontSize ?? 12.0).clamp(6.0, 22.0);
      final memoTextWidth = width - 25.0;
      final hasJpMemo = RegExp(r'[\u3000-\u9FFF\uF900-\uFAFF]').hasMatch(memoText!);
      final avgMemoCharW = hasJpMemo
          ? effectiveMemoFont * 0.95
          : effectiveMemoFont * 0.55;
      final memoCharsPerLine = (memoTextWidth / avgMemoCharW).floor().clamp(1, 100);
      final memoLines = (memoText!.length / memoCharsPerLine).ceil().clamp(1, 40);
      h += memoLines * (effectiveMemoFont * 1.3) + 4;
    }
    // YouTubeサムネイル / mp4サムネイル高さ
    final hasYtId = (youtubeUrl ?? '').isNotEmpty &&
        _extractVideoId(youtubeUrl ?? '') != null;
    final hasMp4 = (youtubeUrl ?? '').isNotEmpty && !hasYtId &&
        _isMp4Url(youtubeUrl!);
    if (hasYtId || hasMp4) {
      h += width * 9 / 16; // 16:9比率のサムネイル
    }
    // リンクバーのみ残す（YouTube/mp4でない通常リンク）
    if ((linkUrl ?? '').isNotEmpty) {
      h += 28.0;
    }
    // 添付ファイル表示分の高さ
    if ((attachmentPath ?? '').isNotEmpty) {
      final ext = attachmentPath!.split('.').last.toLowerCase();
      if (ext == 'jpg' || ext == 'jpeg' || ext == 'png') {
        h += width * 0.6; // 画像プレビュー
      } else {
        h += 36.0; // PDFアイコンバー
      }
    }
    return h;
  }

  static bool _isMp4Url(String url) {
    final lower = url.toLowerCase();
    return lower.endsWith('.mp4') ||
        lower.endsWith('.m4v') ||
        lower.endsWith('.mov') ||
        lower.contains('.mp4?') ||
        lower.contains('/mp4/');
  }

  static String? _extractVideoId(String url) {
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

  /// 指定方向のアンカー座標を返す
  /// メモ・サムネイル含むvisualHeightの中心から接続
  Offset anchorPoint(AnchorDirection dir) {
    final vh = visualHeight;
    switch (dir) {
      case AnchorDirection.north:
        return Offset(position.dx + width / 2, position.dy);
      case AnchorDirection.south:
        return Offset(position.dx + width / 2, position.dy + vh);
      case AnchorDirection.east:
        return Offset(position.dx + width, position.dy + vh / 2);
      case AnchorDirection.west:
        return Offset(position.dx, position.dy + vh / 2);
      case AnchorDirection.northEast:
        return Offset(position.dx + width, position.dy);
      case AnchorDirection.northWest:
        return Offset(position.dx, position.dy);
      case AnchorDirection.southEast:
        return Offset(position.dx + width, position.dy + vh);
      case AnchorDirection.southWest:
        return Offset(position.dx, position.dy + vh);
    }
  }

  /// ノード中心（visualHeightを使用）
  Offset get center => Offset(position.dx + width / 2, position.dy + visualHeight / 2);

  MindMapNode copyWith({
    String? title,
    Offset? position,
    NodeContentType? contentType,
    String? memoText,
    String? youtubeUrl,
    String? linkUrl,
    Color? color,
    double? width,
    double? height,
    bool? collapsed,
    NodeAnchorMode? anchorMode,
    String? attachmentPath,
    String? attachmentName,
    Object? titleFontSize = _sentinel,
    Object? memoFontSize = _sentinel,
    String? videoStorageUrl,
    String? attachmentStorageUrl,
    String? videoThumbnailPath,
  }) {
    return MindMapNode(
      id: id,
      title: title ?? this.title,
      position: position ?? this.position,
      contentType: contentType ?? this.contentType,
      memoText: memoText ?? this.memoText,
      youtubeUrl: youtubeUrl ?? this.youtubeUrl,
      linkUrl: linkUrl ?? this.linkUrl,
      color: color ?? this.color,
      width: width ?? this.width,
      height: height ?? this.height,
      collapsed: collapsed ?? this.collapsed,
      anchorMode: anchorMode ?? this.anchorMode,
      attachmentPath: attachmentPath ?? this.attachmentPath,
      attachmentName: attachmentName ?? this.attachmentName,
      titleFontSize: titleFontSize == _sentinel
          ? this.titleFontSize
          : titleFontSize as double?,
      memoFontSize: memoFontSize == _sentinel
          ? this.memoFontSize
          : memoFontSize as double?,
      videoStorageUrl: videoStorageUrl ?? this.videoStorageUrl,
      attachmentStorageUrl: attachmentStorageUrl ?? this.attachmentStorageUrl,
      videoThumbnailPath: videoThumbnailPath ?? this.videoThumbnailPath,
    );
  }

  static const Object _sentinel = Object();

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'title': title,
      'x': position.dx,
      'y': position.dy,
      'contentType': contentType.index,
      'memoText': memoText,
      'youtubeUrl': youtubeUrl,
      'linkUrl': linkUrl,
      'color': color.toARGB32(),
      'width': width,
      'height': height,
      'collapsed': collapsed,
      'anchorMode': anchorMode.index,
      'attachmentPath': attachmentPath,
      'attachmentName': attachmentName,
      'titleFontSize': titleFontSize,
      'memoFontSize': memoFontSize,
      'videoStorageUrl': videoStorageUrl,
      'attachmentStorageUrl': attachmentStorageUrl,
      'videoThumbnailPath': videoThumbnailPath,
    };
  }

  factory MindMapNode.fromJson(Map<String, dynamic> json) {
    final ctIndex = (json['contentType'] as int?) ?? 0;
    final ct = ctIndex < NodeContentType.values.length
        ? NodeContentType.values[ctIndex]
        : NodeContentType.none;
    return MindMapNode(
      id: json['id'] as String,
      title: json['title'] as String,
      position: Offset(
        (json['x'] as num).toDouble(),
        (json['y'] as num).toDouble(),
      ),
      contentType: ct,
      memoText: json['memoText'] as String?,
      youtubeUrl: json['youtubeUrl'] as String?,
      linkUrl: json['linkUrl'] as String?,
      color: Color(json['color'] as int),
      width: (json['width'] as num?)?.toDouble() ?? 140.0,
      height: (json['height'] as num?)?.toDouble() ?? 42.0,
      collapsed: json['collapsed'] as bool? ?? false,
      anchorMode: NodeAnchorMode.values[
          (json['anchorMode'] as int?) ?? 0],
      attachmentPath: json['attachmentPath'] as String?,
      attachmentName: json['attachmentName'] as String?,
      titleFontSize: (json['titleFontSize'] as num?)?.toDouble(),
      memoFontSize: (json['memoFontSize'] as num?)?.toDouble(),
      videoStorageUrl: json['videoStorageUrl'] as String?,
      attachmentStorageUrl: json['attachmentStorageUrl'] as String?,
      videoThumbnailPath: json['videoThumbnailPath'] as String?,
    );
  }
}
