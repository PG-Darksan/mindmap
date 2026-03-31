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

  const NodeConnection({
    required this.fromId,
    required this.fromAnchor,
    required this.toId,
    required this.toAnchor,
  });

  Map<String, dynamic> toJson() => {
        'fromId': fromId,
        'fromAnchor': fromAnchor.index,
        'toId': toId,
        'toAnchor': toAnchor.index,
      };

  factory NodeConnection.fromJson(Map<String, dynamic> json) {
    return NodeConnection(
      fromId: json['fromId'] as String,
      fromAnchor: AnchorDirection.values[json['fromAnchor'] as int],
      toId: json['toId'] as String,
      toAnchor: AnchorDirection.values[json['toAnchor'] as int],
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

  MindMapNode({
    required this.id,
    required this.title,
    required this.position,
    this.contentType = NodeContentType.none,
    this.memoText,
    this.youtubeUrl,
    this.linkUrl,
    Color? color,
    this.width = 140.0,
    this.height = 42.0,
    this.collapsed = false,
    this.anchorMode = NodeAnchorMode.twoWay,
    this.attachmentPath,
    this.attachmentName,
  }) : color = color ?? const Color(0xFF6C63FF);

  /// YouTube/リンク/メモを含めた実際の表示高さ
  double get visualHeight {
    double h = height;
    // メモ全文表示分の追加高さ
    if ((memoText ?? '').isNotEmpty) {
      final fontSize = (width / 11 * 0.75).clamp(8.0, 16.0);
      final charsPerLine = (width / fontSize * 1.2).ceil();
      final lines = (memoText!.length / charsPerLine).ceil().clamp(1, 20);
      h += lines * (fontSize + 3);
    }
    if ((youtubeUrl ?? '').isNotEmpty) {
      final videoId = _extractVideoId(youtubeUrl!);
      if (videoId != null) h += width * 9 / 16;
    } else if ((linkUrl ?? '').isNotEmpty) {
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

  /// 指定方向のアンカー座標を返す（visualHeightを使用）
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
    );
  }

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
    };
  }

  factory MindMapNode.fromJson(Map<String, dynamic> json) {
    // contentType のインデックスが範囲外にならないようにクランプ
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
    );
  }
}
