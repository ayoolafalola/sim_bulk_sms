import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme.dart';
import '../../platform/contacts_plus/contacts_plus_api.dart';
import '../campaigns/campaign_labels.dart';
import '../campaigns/message_counter.dart';
import '../organizations/organizations_controller.dart';
import 'workspace_labels.dart';

/// One conversation in an organisation's shared inbox, and the reply box.
/// Replies go from the organisation's linked phone, not this one.
class WorkspaceThreadScreen extends ConsumerStatefulWidget {
  const WorkspaceThreadScreen({super.key, required this.organizationId, required this.threadId});
  final String organizationId, threadId;

  @override
  ConsumerState<WorkspaceThreadScreen> createState() => _WorkspaceThreadScreenState();
}

class _WorkspaceThreadScreenState extends ConsumerState<WorkspaceThreadScreen> {
  final _reply = TextEditingController();
  Map<String, dynamic>? _thread;
  String? _error;
  bool _sending = false;
  static const _maxReply = 1000;

  String get _cacheName => 'thread:${widget.threadId}';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _reply.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final store = ref.read(workspaceStoreProvider);
    final cached = await store.cached(widget.organizationId, _cacheName);
    if (cached != null && mounted && _thread == null) setState(() => _thread = cached);
    try {
      final t = await ref.read(workspaceTransportProvider).thread(widget.organizationId, widget.threadId);
      await store.cache(widget.organizationId, _cacheName, t);
      if (mounted) {
        setState(() {
          _thread = t;
          _error = null;
        });
      }
    } on ContactsPlusException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  Future<void> _send() async {
    final body = _reply.text.trim();
    if (body.isEmpty || _sending) return;
    // Shown at once as queued; taken back if it can't go.
    final before = _thread;
    setState(() {
      _sending = true;
      _thread = {
        ...?_thread,
        'messages': [
          ...((_thread?['messages'] as List?) ?? const []),
          {
            'direction': 'out',
            'body': body,
            'by': 'You',
            'at': DateTime.now().toUtc().toIso8601String(),
            'status': 'queued'
          },
        ],
      };
      _reply.clear();
    });
    try {
      await ref.read(workspaceTransportProvider).reply(widget.organizationId, widget.threadId, body);
      await _load();
    } on ContactsPlusException catch (e) {
      if (mounted) {
        setState(() => _thread = before);
        _reply.text = body;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = _thread;
    final c = AppColors.of(context);
    final messages = [for (final m in (t?['messages'] as List? ?? const []).cast<Map>()) m.cast<String, dynamic>()];
    // The server gives the number only for someone it has no name for.
    final title = threadTitle(t);
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: Column(children: [
        if (_error != null && t == null)
          Expanded(child: Center(child: Padding(padding: const EdgeInsets.all(24), child: Text(_error!))))
        else if (t == null)
          const Expanded(child: Center(child: CircularProgressIndicator()))
        else
          Expanded(
            child: RefreshIndicator(
              onRefresh: _load,
              child: ListView.builder(
                reverse: true,
                padding: const EdgeInsets.all(16),
                itemCount: messages.length,
                itemBuilder: (context, i) {
                  final m = messages[messages.length - 1 - i];
                  final out = m['direction'] == 'out';
                  final at = serverTime(m['at']);
                  return Align(
                    alignment: out ? Alignment.centerRight : Alignment.centerLeft,
                    child: Container(
                      constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.78),
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      decoration: BoxDecoration(
                        color: out ? c.successBg : c.neutralBg,
                        borderRadius: BorderRadius.circular(18),
                      ),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        SelectableText('${m['body'] ?? ''}'),
                        const SizedBox(height: 4),
                        Text(
                          [
                            if (out && m['by'] != null) '${m['by']}',
                            if (at != null) formatWhen(at),
                            if (out && m['status'] != null) _statusWord('${m['status']}'),
                          ].join(' · '),
                          style: TextStyle(fontSize: 11, color: c.muted),
                        ),
                      ]),
                    ),
                  );
                },
              ),
            ),
          ),
        Material(
          elevation: 3,
          color: Theme.of(context).colorScheme.surface,
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Expanded(
                    child: TextField(
                      controller: _reply,
                      minLines: 1,
                      maxLines: 5,
                      maxLength: _maxReply,
                      decoration: const InputDecoration(hintText: 'Reply', counterText: ''),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Send reply',
                    onPressed: _sending || t == null ? null : _send,
                    icon: const Icon(Icons.send),
                  ),
                ]),
                ReplyCounter(controller: _reply, maxLength: _maxReply),
              ]),
            ),
          ),
        ),
      ]),
    );
  }
}

String _statusWord(String s) => switch (s) {
      'queued' || 'claimed' => 'Sending',
      'sent' => 'Sent',
      'delivered' => 'Delivered',
      'failed' => 'Failed',
      _ => s,
    };
