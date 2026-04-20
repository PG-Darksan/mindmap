import 'package:flutter/material.dart';
import 'dart:async';
import '../providers/mind_map_provider.dart';

/// メッセージング機能ダイアログ
/// - ユーザー名設定
/// - 受信箱
/// - メッセージ送信（個別UID指定 or グループ全員）
class MessagingDialog extends StatefulWidget {
  final MindMapProvider provider;
  const MessagingDialog({super.key, required this.provider});

  @override
  State<MessagingDialog> createState() => _MessagingDialogState();
}

class _MessagingDialogState extends State<MessagingDialog> {
  int _tab = 0; // 0=受信箱, 1=送信, 2=設定
  List<Map<String, dynamic>>? _messages;
  bool _loading = false;
  Timer? _pollTimer;

  // 送信フォーム
  String _sendMode = 'group'; // 'group' or 'uid'
  String? _selectedGroupId;
  final TextEditingController _toUidCtrl = TextEditingController();
  final TextEditingController _msgCtrl = TextEditingController();
  bool _sending = false;
  String? _sendError;
  String? _sendSuccess;

  // 設定
  late final TextEditingController _nameCtrl;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(text: widget.provider.displayName);
    _selectedGroupId = widget.provider.currentGroupId;
    _loadMessages();
    // 30秒ごとに自動更新
    _pollTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted && _tab == 0) _loadMessages();
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _toUidCtrl.dispose();
    _msgCtrl.dispose();
    _nameCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadMessages() async {
    setState(() => _loading = true);
    final list = await widget.provider.fetchMyMessages();
    if (!mounted) return;
    setState(() {
      _messages = list;
      _loading = false;
    });
  }

  Future<void> _send() async {
    setState(() {
      _sending = true;
      _sendError = null;
      _sendSuccess = null;
    });
    try {
      final text = _msgCtrl.text;
      bool ok;
      if (_sendMode == 'group') {
        if (_selectedGroupId == null) {
          throw Exception('送信先グループを選択してください');
        }
        ok = await widget.provider.sendMessage(
            toGroupId: _selectedGroupId, text: text);
      } else {
        final uid = _toUidCtrl.text.trim();
        if (uid.isEmpty) throw Exception('宛先UIDを入力してください');
        ok = await widget.provider.sendMessage(toUid: uid, text: text);
      }
      if (!mounted) return;
      setState(() {
        _sending = false;
        _sendSuccess = ok ? '送信しました' : '送信に失敗しました';
        if (ok) _msgCtrl.clear();
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _sending = false;
        _sendError = e.toString();
      });
    }
  }

  Future<void> _saveName() async {
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) return;
    await widget.provider.setDisplayName(name);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('ユーザー名を保存しました'),
        backgroundColor: Color(0xFF43B97F),
        duration: Duration(seconds: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: const Color(0xFF1E1E2E),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      title: Row(children: [
        const Icon(Icons.chat_bubble_rounded,
            color: Color(0xFFBA68C8), size: 20),
        const SizedBox(width: 8),
        const Text('メッセージ',
            style: TextStyle(color: Colors.white, fontSize: 16)),
        const Spacer(),
        IconButton(
          icon: const Icon(Icons.close, color: Colors.white54, size: 18),
          onPressed: () => Navigator.pop(context),
        ),
      ]),
      content: SizedBox(
        width: 420,
        height: 480,
        child: Column(children: [
          // タブ
          Row(children: [
            _tabBtn('受信箱', 0, icon: Icons.inbox_rounded),
            const SizedBox(width: 6),
            _tabBtn('送信', 1, icon: Icons.send_rounded),
            const SizedBox(width: 6),
            _tabBtn('設定', 2, icon: Icons.person_rounded),
            const Spacer(),
            if (_tab == 0)
              IconButton(
                icon: const Icon(Icons.refresh_rounded,
                    color: Colors.white54, size: 18),
                tooltip: '更新',
                onPressed: _loadMessages,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
              ),
          ]),
          const SizedBox(height: 12),
          Expanded(
            child: _tab == 0
                ? _buildInbox()
                : _tab == 1
                    ? _buildSendForm()
                    : _buildSettings(),
          ),
        ]),
      ),
    );
  }

  Widget _tabBtn(String label, int idx, {IconData? icon}) {
    final selected = _tab == idx;
    const color = Color(0xFFBA68C8);
    return GestureDetector(
      onTap: () => setState(() => _tab = idx),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? color.withValues(alpha: 0.15) : Colors.transparent,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: selected ? color : Colors.white24),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (icon != null) ...[
            Icon(icon, color: selected ? color : Colors.white38, size: 12),
            const SizedBox(width: 4),
          ],
          Text(label,
              style: TextStyle(
                  color: selected ? color : Colors.white54,
                  fontSize: 11,
                  fontWeight: FontWeight.w600)),
        ]),
      ),
    );
  }

  Widget _buildInbox() {
    if (_loading) {
      return const Center(
          child: CircularProgressIndicator(color: Color(0xFFBA68C8)));
    }
    if (_messages == null || _messages!.isEmpty) {
      return const Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.inbox_rounded, color: Colors.white24, size: 40),
          SizedBox(height: 8),
          Text('メッセージはありません',
              style: TextStyle(color: Colors.white38, fontSize: 13)),
        ]),
      );
    }
    return ListView.builder(
      itemCount: _messages!.length,
      itemBuilder: (_, i) => _buildMessageItem(_messages![i]),
    );
  }

  Widget _buildMessageItem(Map<String, dynamic> msg) {
    final isFromMe = msg['isFromMe'] as bool? ?? false;
    final isRead = msg['read'] as bool? ?? false;
    final ts = msg['timestamp'] as String? ?? '';
    final dt = DateTime.tryParse(ts)?.toLocal();
    final dtStr = dt != null
        ? '${dt.month}/${dt.day} ${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}'
        : '';
    final fromName = msg['fromName'] as String? ?? '匿名';
    final toGroupId = msg['toGroupId'] as String? ?? '';
    final toUid = msg['toUid'] as String? ?? '';
    final text = msg['text'] as String? ?? '';
    final msgId = msg['id'] as String;
    final color = isFromMe
        ? const Color(0xFF6C63FF)
        : (isRead
            ? Colors.white.withValues(alpha: 0.06)
            : const Color(0xFFBA68C8).withValues(alpha: 0.18));

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
            color: isFromMe
                ? const Color(0xFF6C63FF).withValues(alpha: 0.5)
                : (isRead
                    ? Colors.white12
                    : const Color(0xFFBA68C8).withValues(alpha: 0.5))),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(
              isFromMe
                  ? Icons.arrow_upward_rounded
                  : Icons.arrow_downward_rounded,
              color: isFromMe ? Colors.white70 : Colors.white54,
              size: 12),
          const SizedBox(width: 4),
          Expanded(
            child: Text(
              isFromMe
                  ? '宛: ${toGroupId.isNotEmpty ? "グループ $toGroupId" : (toUid.isNotEmpty ? "UID:${toUid.length > 8 ? "${toUid.substring(0, 8)}..." : toUid}" : "")}'
                  : 'From: $fromName${toGroupId.isNotEmpty ? "（グループ $toGroupId）" : ""}',
              style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 10,
                  fontWeight: FontWeight.w600),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Text(dtStr,
              style: const TextStyle(color: Colors.white38, fontSize: 10)),
        ]),
        const SizedBox(height: 6),
        Text(text,
            style: const TextStyle(color: Colors.white, fontSize: 13)),
        const SizedBox(height: 4),
        Row(children: [
          if (!isFromMe && !isRead) ...[
            TextButton.icon(
              icon: const Icon(Icons.mark_email_read_rounded,
                  color: Color(0xFF43B97F), size: 12),
              label: const Text('既読',
                  style: TextStyle(
                      color: Color(0xFF43B97F), fontSize: 10)),
              style: TextButton.styleFrom(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap),
              onPressed: () async {
                await widget.provider.markMessageRead(msgId);
                _loadMessages();
              },
            ),
            const Spacer(),
          ] else
            const Spacer(),
          TextButton.icon(
            icon: const Icon(Icons.delete_outline_rounded,
                color: Colors.white24, size: 12),
            label: const Text('削除',
                style: TextStyle(color: Colors.white24, fontSize: 10)),
            style: TextButton.styleFrom(
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap),
            onPressed: () async {
              final ok = await widget.provider.deleteMessage(msgId);
              if (ok) _loadMessages();
            },
          ),
        ]),
      ]),
    );
  }

  Widget _buildSendForm() {
    final groups = widget.provider.joinedGroupIds;
    return SingleChildScrollView(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('宛先',
            style: TextStyle(color: Colors.white54, fontSize: 12)),
        const SizedBox(height: 6),
        Row(children: [
          Expanded(
            child: GestureDetector(
              onTap: () => setState(() => _sendMode = 'group'),
              child: Container(
                padding: const EdgeInsets.symmetric(vertical: 8),
                decoration: BoxDecoration(
                  color: _sendMode == 'group'
                      ? const Color(0xFFBA68C8).withValues(alpha: 0.2)
                      : Colors.white.withValues(alpha: 0.05),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                      color: _sendMode == 'group'
                          ? const Color(0xFFBA68C8)
                          : Colors.white12),
                ),
                child: Center(
                  child: Text('グループ全員',
                      style: TextStyle(
                          color: _sendMode == 'group'
                              ? const Color(0xFFBA68C8)
                              : Colors.white54,
                          fontSize: 12,
                          fontWeight: FontWeight.w600)),
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: GestureDetector(
              onTap: () => setState(() => _sendMode = 'uid'),
              child: Container(
                padding: const EdgeInsets.symmetric(vertical: 8),
                decoration: BoxDecoration(
                  color: _sendMode == 'uid'
                      ? const Color(0xFFBA68C8).withValues(alpha: 0.2)
                      : Colors.white.withValues(alpha: 0.05),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                      color: _sendMode == 'uid'
                          ? const Color(0xFFBA68C8)
                          : Colors.white12),
                ),
                child: Center(
                  child: Text('個別 (UID)',
                      style: TextStyle(
                          color: _sendMode == 'uid'
                              ? const Color(0xFFBA68C8)
                              : Colors.white54,
                          fontSize: 12,
                          fontWeight: FontWeight.w600)),
                ),
              ),
            ),
          ),
        ]),
        const SizedBox(height: 12),
        if (_sendMode == 'group') ...[
          if (groups.isEmpty)
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Colors.redAccent.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Text(
                'グループに参加していません。設定タブからグループに参加してください。',
                style: TextStyle(color: Colors.redAccent, fontSize: 11),
              ),
            )
          else
            DropdownButtonFormField<String>(
              initialValue: groups.contains(_selectedGroupId)
                  ? _selectedGroupId
                  : groups.first,
              dropdownColor: const Color(0xFF1E1E2E),
              style: const TextStyle(color: Colors.white, fontSize: 13),
              decoration: InputDecoration(
                filled: true,
                fillColor: Colors.white.withValues(alpha: 0.05),
                border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: BorderSide.none),
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              ),
              items: groups
                  .map((g) => DropdownMenuItem(value: g, child: Text(g)))
                  .toList(),
              onChanged: (v) => setState(() => _selectedGroupId = v),
            ),
        ] else
          TextField(
            controller: _toUidCtrl,
            style: const TextStyle(color: Colors.white, fontSize: 13),
            decoration: InputDecoration(
              hintText: '宛先のUID（端末固有ID）',
              hintStyle: const TextStyle(color: Colors.white24, fontSize: 12),
              filled: true,
              fillColor: Colors.white.withValues(alpha: 0.05),
              border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: BorderSide.none),
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            ),
          ),
        const SizedBox(height: 14),
        const Text('メッセージ',
            style: TextStyle(color: Colors.white54, fontSize: 12)),
        const SizedBox(height: 6),
        TextField(
          controller: _msgCtrl,
          maxLines: 5,
          style: const TextStyle(color: Colors.white, fontSize: 13),
          decoration: InputDecoration(
            hintText: 'メッセージを入力',
            hintStyle: const TextStyle(color: Colors.white24, fontSize: 12),
            filled: true,
            fillColor: Colors.white.withValues(alpha: 0.05),
            border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: BorderSide.none),
            contentPadding: const EdgeInsets.all(12),
          ),
        ),
        const SizedBox(height: 12),
        if (_sendError != null)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: Colors.redAccent.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(_sendError!,
                style: const TextStyle(
                    color: Colors.redAccent, fontSize: 11)),
          ),
        if (_sendSuccess != null)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: const Color(0xFF43B97F).withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(_sendSuccess!,
                style: const TextStyle(
                    color: Color(0xFF43B97F), fontSize: 11)),
          ),
        const SizedBox(height: 8),
        SizedBox(
          width: double.infinity,
          child: ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFBA68C8),
                padding: const EdgeInsets.symmetric(vertical: 12)),
            icon: _sending
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                        strokeWidth: 2, color: Colors.white))
                : const Icon(Icons.send_rounded,
                    size: 16, color: Colors.white),
            label: Text(_sending ? '送信中...' : '送信',
                style: const TextStyle(
                    color: Colors.white, fontWeight: FontWeight.w700)),
            onPressed: _sending ? null : _send,
          ),
        ),
      ]),
    );
  }

  Widget _buildSettings() {
    final uid = widget.provider.currentUid ?? '';
    return SingleChildScrollView(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('ユーザー名',
            style: TextStyle(color: Colors.white54, fontSize: 12)),
        const SizedBox(height: 6),
        TextField(
          controller: _nameCtrl,
          style: const TextStyle(color: Colors.white, fontSize: 13),
          decoration: InputDecoration(
            hintText: '表示名を入力',
            hintStyle: const TextStyle(color: Colors.white24, fontSize: 12),
            filled: true,
            fillColor: Colors.white.withValues(alpha: 0.05),
            border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: BorderSide.none),
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          ),
        ),
        const SizedBox(height: 8),
        SizedBox(
          width: double.infinity,
          child: ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFBA68C8),
                padding: const EdgeInsets.symmetric(vertical: 10)),
            icon: const Icon(Icons.save_rounded,
                size: 16, color: Colors.white),
            label: const Text('保存',
                style: TextStyle(
                    color: Colors.white, fontWeight: FontWeight.w700)),
            onPressed: _saveName,
          ),
        ),
        const SizedBox(height: 24),
        const Text('あなたのUID',
            style: TextStyle(color: Colors.white54, fontSize: 12)),
        const SizedBox(height: 6),
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.05),
            borderRadius: BorderRadius.circular(8),
          ),
          child: SelectableText(
            uid.isEmpty ? '（未取得）' : uid,
            style: const TextStyle(
                color: Colors.white,
                fontSize: 11,
                fontFamily: 'monospace'),
          ),
        ),
        const SizedBox(height: 4),
        const Text(
          'UID は端末固有のIDです。相手にこのUIDを伝えると、個別メッセージを送ってもらえます。',
          style: TextStyle(color: Colors.white38, fontSize: 10),
        ),
        const SizedBox(height: 16),
        const Text('参加中のグループ',
            style: TextStyle(color: Colors.white54, fontSize: 12)),
        const SizedBox(height: 6),
        if (widget.provider.joinedGroupIds.isEmpty)
          const Text('（なし）',
              style: TextStyle(color: Colors.white38, fontSize: 11))
        else
          ...widget.provider.joinedGroupIds.map((g) => Container(
                margin: const EdgeInsets.only(bottom: 4),
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.05),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Row(children: [
                  const Icon(Icons.group_rounded,
                      color: Color(0xFF43B97F), size: 14),
                  const SizedBox(width: 6),
                  Text(g,
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontFamily: 'monospace')),
                  if (g == widget.provider.currentGroupId) ...[
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 1),
                      decoration: BoxDecoration(
                        color: const Color(0xFF43B97F).withValues(alpha: 0.2),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: const Text('アクティブ',
                          style: TextStyle(
                              color: Color(0xFF43B97F),
                              fontSize: 9,
                              fontWeight: FontWeight.w700)),
                    ),
                  ],
                ]),
              )),
      ]),
    );
  }
}
