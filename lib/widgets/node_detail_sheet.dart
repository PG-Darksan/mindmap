import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:flutter_colorpicker/flutter_colorpicker.dart';
import 'package:url_launcher/url_launcher.dart';
import '../models/mind_map_node.dart';
import '../providers/mind_map_provider.dart';
import '../widgets/node_widget.dart';

class NodeDetailSheet extends StatefulWidget {
  final MindMapNode node;
  final int initialTabIndex;
  const NodeDetailSheet(
      {super.key, required this.node, this.initialTabIndex = 0});

  @override
  State<NodeDetailSheet> createState() => _NodeDetailSheetState();
}

class _NodeDetailSheetState extends State<NodeDetailSheet>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;
  late TextEditingController _titleCtrl;
  late TextEditingController _memoCtrl;
  late TextEditingController _linkCtrl;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(
        length: 3, vsync: this, initialIndex: widget.initialTabIndex);
    _titleCtrl = TextEditingController(text: widget.node.title);
    _memoCtrl = TextEditingController(text: widget.node.memoText ?? '');
    final existingLink = (widget.node.linkUrl ?? '').isNotEmpty
        ? widget.node.linkUrl!
        : (widget.node.youtubeUrl ?? '');
    _linkCtrl = TextEditingController(text: existingLink);
  }

  @override
  void dispose() {
    _tabController.dispose();
    _titleCtrl.dispose();
    _memoCtrl.dispose();
    _linkCtrl.dispose();
    super.dispose();
  }

  void _save() {
    final provider = context.read<MindMapProvider>();
    provider.updateNodeTitle(widget.node.id, _titleCtrl.text.trim());
    provider.updateNodeMemo(widget.node.id, _memoCtrl.text.trim());
    final url = _linkCtrl.text.trim();
    final videoId = NodeWidget.extractVideoId(url);
    if (videoId != null) {
      provider.updateNodeYoutube(widget.node.id, url);
      provider.updateNodeLink(widget.node.id, '');
    } else {
      provider.updateNodeLink(widget.node.id, url);
      provider.updateNodeYoutube(widget.node.id, '');
    }
    Navigator.pop(context);
  }

  void _showColorPicker() {
    Color pickerColor = widget.node.color;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('ノードカラーを選択'),
        content: SingleChildScrollView(
          child: ColorPicker(
            pickerColor: pickerColor,
            onColorChanged: (c) => pickerColor = c,
            pickerAreaHeightPercent: 0.8,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('キャンセル'),
          ),
          ElevatedButton(
            onPressed: () {
              context
                  .read<MindMapProvider>()
                  .updateNodeColor(widget.node.id, pickerColor);
              Navigator.pop(ctx);
            },
            child: const Text('決定'),
          ),
        ],
      ),
    );
  }

  void _openLinkEmbed(String url) {
    final videoId = NodeWidget.extractVideoId(url);
    if (videoId != null) {
      // YouTube → WebView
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
      // 汎用リンク → 外部ブラウザ
      final uri = Uri.tryParse(url);
      if (uri != null) {
        launchUrl(uri, mode: LaunchMode.externalApplication);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return DraggableScrollableSheet(
      initialChildSize: 0.7,
      minChildSize: 0.4,
      maxChildSize: 0.95,
      expand: false,
      builder: (_, scrollController) {
        return Focus(
          autofocus: true,
          onKeyEvent: (node, event) {
            if (event is KeyDownEvent &&
                event.logicalKey == LogicalKeyboardKey.escape) {
              // Escでも保存して閉じる（途中まで変更したものを破棄しない）
              _save();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: Container(
            decoration: const BoxDecoration(
              color: Color(0xFF1E1E2E),
              borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
            ),
            child: Column(
              children: [
                Container(
                  margin: const EdgeInsets.symmetric(vertical: 10),
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.white24,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Row(
                    children: [
                      GestureDetector(
                        onTap: _showColorPicker,
                        child: Container(
                          width: 28,
                          height: 28,
                          decoration: BoxDecoration(
                            color: widget.node.color,
                            shape: BoxShape.circle,
                            border: Border.all(color: Colors.white30),
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextField(
                          controller: _titleCtrl,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                          ),
                          decoration: const InputDecoration(
                            hintText: 'ノードのタイトル',
                            hintStyle: TextStyle(color: Colors.white38),
                            border: InputBorder.none,
                          ),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.check_circle,
                            color: Color(0xFF6C63FF)),
                        onPressed: _save,
                      ),
                    ],
                  ),
                ),
                TabBar(
                  controller: _tabController,
                  indicatorColor: const Color(0xFF6C63FF),
                  labelColor: Colors.white,
                  unselectedLabelColor: Colors.white38,
                  tabs: const [
                    Tab(icon: Icon(Icons.info_outline, size: 20), text: '情報'),
                    Tab(icon: Icon(Icons.notes, size: 20), text: 'メモ'),
                    Tab(
                        icon: Icon(Icons.link_rounded, size: 20),
                        text: 'リンク'),
                  ],
                ),
                Expanded(
                  child: TabBarView(
                    controller: _tabController,
                    children: [
                      _buildInfoTab(),
                      _buildMemoTab(scrollController),
                      _buildLinkTab(),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildInfoTab() {
    final node = context.watch<MindMapProvider>().nodes[widget.node.id];
    if (node == null) return const SizedBox();
    final linkText = (node.linkUrl ?? '').isNotEmpty
        ? node.linkUrl!
        : (node.youtubeUrl ?? '').isNotEmpty
            ? node.youtubeUrl!
            : 'なし';
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _infoTile('タイトル', node.title),
          _infoTile('メモ',
              (node.memoText ?? '').isEmpty ? 'なし' : node.memoText!),
          _infoTile('リンク', linkText),
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: _showColorPicker,
              icon: Container(
                width: 16,
                height: 16,
                decoration: BoxDecoration(
                    color: node.color, shape: BoxShape.circle),
              ),
              label: const Text('カラーを変更',
                  style: TextStyle(color: Colors.white70)),
              style: OutlinedButton.styleFrom(
                side: const BorderSide(color: Colors.white24),
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12)),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _infoTile(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label,
              style: const TextStyle(color: Colors.white38, fontSize: 11)),
          const SizedBox(height: 4),
          Text(value,
              style: const TextStyle(color: Colors.white, fontSize: 14)),
        ],
      ),
    );
  }

  Widget _buildMemoTab(ScrollController scrollController) {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        children: [
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.05),
                borderRadius: BorderRadius.circular(12),
              ),
              child: TextField(
                controller: _memoCtrl,
                maxLines: null,
                expands: true,
                style: const TextStyle(color: Colors.white, fontSize: 14),
                decoration: const InputDecoration(
                  contentPadding:
                      EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                  hintText: 'メモを入力...',
                  hintStyle: TextStyle(color: Colors.white38),
                  border: InputBorder.none,
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              onPressed: _save,
              icon: const Icon(Icons.save_outlined),
              label: const Text('保存'),
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF6C63FF),
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLinkTab() {
    final url = _linkCtrl.text.trim();
    final videoId = NodeWidget.extractVideoId(url);
    final hasUrl = url.isNotEmpty;

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Container(
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.05),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: TextField(
                    controller: _linkCtrl,
                    style:
                        const TextStyle(color: Colors.white, fontSize: 14),
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(
                      contentPadding: EdgeInsets.symmetric(
                          horizontal: 16, vertical: 14),
                      hintText: 'URLを貼り付け',
                      hintStyle: TextStyle(color: Colors.white38),
                      border: InputBorder.none,
                      prefixIcon: Icon(Icons.link, color: Colors.white38),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              ElevatedButton(
                onPressed: () {
                  final prov = context.read<MindMapProvider>();
                  final inputUrl = _linkCtrl.text.trim();
                  final vid = NodeWidget.extractVideoId(inputUrl);
                  if (vid != null) {
                    prov.updateNodeYoutube(widget.node.id, inputUrl);
                    prov.updateNodeLink(widget.node.id, '');
                  } else {
                    prov.updateNodeLink(widget.node.id, inputUrl);
                    prov.updateNodeYoutube(widget.node.id, '');
                  }
                  setState(() {});
                },
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF4FC3F7),
                  padding: const EdgeInsets.symmetric(
                      vertical: 14, horizontal: 16),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                child: const Icon(Icons.save_outlined, color: Colors.white),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: hasUrl
                  ? GestureDetector(
                      onTap: () => _openLinkEmbed(url),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          if (videoId != null)
                            Image.network(
                              NodeWidget.thumbnailUrl(videoId),
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => Container(
                                color: Colors.black54,
                                child: const Center(
                                  child: Icon(Icons.broken_image_outlined,
                                      color: Colors.white38, size: 48),
                                ),
                              ),
                            )
                          else
                            Container(
                              color: const Color(0xFF1A1A30),
                              child: Center(
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(Icons.language_rounded,
                                        color: Colors.white38, size: 48),
                                    const SizedBox(height: 8),
                                    Text(
                                      Uri.tryParse(url)?.host ?? url,
                                      style: const TextStyle(
                                          color: Colors.white54, fontSize: 13),
                                      textAlign: TextAlign.center,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          Container(
                            color: Colors.black.withValues(alpha: 0.3),
                            child: Center(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    videoId != null
                                        ? Icons.play_circle_fill_rounded
                                        : Icons.open_in_browser_rounded,
                                    color: Colors.white,
                                    size: 56,
                                  ),
                                  const SizedBox(height: 8),
                                  const Text('タップして開く',
                                      style: TextStyle(
                                          color: Colors.white70,
                                          fontSize: 13)),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    )
                  : Container(
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.05),
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: const Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.link_rounded,
                                color: Colors.white24, size: 48),
                            SizedBox(height: 12),
                            Text(
                              'URLを入力して\n保存ボタンを押してください',
                              style: TextStyle(
                                  color: Colors.white38, fontSize: 13),
                              textAlign: TextAlign.center,
                            ),
                          ],
                        ),
                      ),
                    ),
            ),
          ),
          if (hasUrl) ...[
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: () => _openLinkEmbed(url),
                icon: Icon(videoId != null
                    ? Icons.play_arrow_rounded
                    : Icons.open_in_browser_rounded),
                label: Text(videoId != null ? '動画を開く' : 'リンクを開く'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: videoId != null
                      ? const Color(0xFFFF0000)
                      : const Color(0xFF4FC3F7),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
            ),
          ],
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              onPressed: _save,
              icon: const Icon(Icons.save_outlined),
              label: const Text('保存して閉じる'),
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF6C63FF),
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ),
          ),
        ],
      ),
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
  late final WebViewController _controller;
  bool _loading = true;
  String _currentTitle = '';

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..setUserAgent(
          'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36')
      ..setNavigationDelegate(NavigationDelegate(
        onPageFinished: (url) {
          if (mounted) setState(() => _loading = false);
          _controller.getTitle().then((title) {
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
    final uri = Uri.tryParse(widget.url);
    final host = uri?.host ?? widget.url;

    return SizedBox(
      height: screenH * 0.85,
      child: Column(
        children: [
          Container(
            margin: const EdgeInsets.symmetric(vertical: 10),
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: Colors.white24,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: Row(
              children: [
                Container(
                  width: 24,
                  height: 24,
                  decoration: const BoxDecoration(
                      color: Color(0xFF4FC3F7), shape: BoxShape.circle),
                  child: const Icon(Icons.language_rounded,
                      color: Colors.white, size: 16),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                      _currentTitle.isNotEmpty ? _currentTitle : host,
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight: FontWeight.bold),
                      overflow: TextOverflow.ellipsis),
                ),
                IconButton(
                  icon:
                      const Icon(Icons.close, color: Colors.white54, size: 20),
                  onPressed: () => Navigator.pop(context),
                ),
              ],
            ),
          ),
          Expanded(
            child: Stack(
              children: [
                ClipRRect(
                  borderRadius:
                      const BorderRadius.vertical(bottom: Radius.circular(20)),
                  child: WebViewWidget(controller: _controller),
                ),
                if (_loading)
                  const Center(
                    child: CircularProgressIndicator(
                        valueColor:
                            AlwaysStoppedAnimation<Color>(Color(0xFF4FC3F7))),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
