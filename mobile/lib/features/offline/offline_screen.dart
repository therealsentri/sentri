import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/i18n/i18n.dart';
import '../../core/widgets/flat.dart';
import 'offline_mesh.dart';
import 'offline_message.dart';

/// The offline message section: a real chat, not a status list. Messages are
/// grouped into conversations with the people around you and survive a restart.
/// Honest about each transport: Nearby (Bluetooth / Wi-Fi Direct) is real, SMS
/// is the emergency rail, and satellite is shown as unavailable.
class OfflineScreen extends StatefulWidget {
  const OfflineScreen({super.key, required this.mesh, required this.i18n});
  final OfflineMesh mesh;
  final I18n i18n;

  @override
  State<OfflineScreen> createState() => _OfflineScreenState();
}

class _OfflineScreenState extends State<OfflineScreen> {
  String? _thread;
  final TextEditingController _chat = TextEditingController();
  final TextEditingController _peer = TextEditingController();

  @override
  void initState() {
    super.initState();
    widget.mesh.addListener(_changed);
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.mesh.removeListener(_changed);
    _chat.dispose();
    _peer.dispose();
    super.dispose();
  }

  String _status(OfflineDelivery s) => switch (s) {
        OfflineDelivery.queued => widget.i18n.t('offline.queued'),
        OfflineDelivery.sent => widget.i18n.t('offline.sent'),
        OfflineDelivery.delivered => widget.i18n.t('offline.delivered'),
        OfflineDelivery.relayed => widget.i18n.t('offline.relayed'),
        OfflineDelivery.failed => widget.i18n.t('offline.failed'),
      };

  Color _colour(OfflineDelivery s) => switch (s) {
        OfflineDelivery.delivered => const Color(0xFF1E9E56),
        OfflineDelivery.relayed => const Color(0xFF6A5FF0),
        OfflineDelivery.sent => const Color(0xFF0E08A3),
        OfflineDelivery.failed => const Color(0xFFB3251B),
        OfflineDelivery.queued => Colors.grey,
      };

  Future<void> _send(String thread) async {
    final body = _chat.text.trim();
    if (body.isEmpty) return;
    _chat.clear();
    await widget.mesh.send(body, thread: thread);
  }

  Widget _statusCard(BuildContext context) {
    final t = widget.i18n.t;
    final m = widget.mesh;
    final available = m.hasTransport;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(available ? Icons.bluetooth_connected : Icons.bluetooth_disabled,
              color: available ? const Color(0xFF1E9E56) : Colors.grey),
          const SizedBox(width: 10),
          Expanded(child: Text(available ? m.transportLabel : t('offline.none'), style: const TextStyle(fontWeight: FontWeight.w700))),
        ]),
        const SizedBox(height: 10),
        Text(t('offline.devices', {'n': '${m.peers.length}'})),
        if (m.peers.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(m.peers.join(' · '), style: TextStyle(fontSize: 12, color: Flat.muted(context))),
          ),
        const SizedBox(height: 12),
        Text(m.satelliteStatus, style: TextStyle(fontSize: 12.5, color: Flat.muted(context))),
        // v85: WHY each rail is or is not up — permission denied, Bluetooth
        // off, no hotspot, no LoRa node. This is what makes 'offline messaging
        // does not work' fixable in two taps instead of a mystery.
        const SizedBox(height: 12),
        for (final line in m.diagnostics)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text(line, style: TextStyle(fontSize: 12.5, height: 1.4, color: Flat.muted(context))),
          ),
        const SizedBox(height: 8),
        Row(children: [
          Expanded(
            child: OutlinedButton.icon(
              onPressed: () async {
                // Start — or restart after fixing a permission or a radio.
                // The permission dialogs only pop when something is missing.
                await m.restart();
              },
              icon: Icon(m.started ? Icons.refresh : Icons.power),
              label: Text(m.started ? t('offline.fix') : t('offline.start')),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: OutlinedButton.icon(
              onPressed: () => unawaited(m.retryPending()),
              icon: const Icon(Icons.send_and_archive),
              label: Text(t('offline.retry')),
            ),
          ),
        ]),
      ]),
    );
  }

  Widget _chatList(BuildContext context) {
    final t = widget.i18n.t;
    final m = widget.mesh;
    final threads = m.threads;
    return FlatPage(
      title: t('offline.title'),
      subtitle: t('offline.subtitle'),
      onRefresh: m.retryPending,
      children: [
        _statusCard(context),
        const SizedBox(height: 22),
        Row(children: [
          Icon(Icons.chat_bubble_outline, color: Theme.of(context).colorScheme.primary),
          const SizedBox(width: 8),
          Text(t('offline.chats'), style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
        ]),
        const SizedBox(height: 10),
        if (threads.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(t('offline.no_chats'), style: TextStyle(color: Flat.muted(context))),
          )
        else
          for (final thread in threads)
            Card(
              child: ListTile(
                leading: CircleAvatar(
                  child: Icon(thread == 'broadcast' ? Icons.campaign_outlined : Icons.person_outline, size: 19),
                ),
                title: Text(thread == 'broadcast' ? t('offline.everyone') : thread,
                    style: const TextStyle(fontWeight: FontWeight.w700)),
                subtitle: Text(m.lastIn(thread), maxLines: 1, overflow: TextOverflow.ellipsis),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => setState(() => _thread = thread),
              ),
            ),
        const SizedBox(height: 18),
        TextField(
          controller: _peer,
          decoration: InputDecoration(
            labelText: t('offline.peer_hint'),
            border: const OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 8),
        FilledButton.tonalIcon(
          onPressed: () {
            final name = _peer.text.trim();
            if (name.isEmpty) return;
            _peer.clear();
            setState(() => _thread = name);
          },
          icon: const Icon(Icons.add_comment_outlined),
          label: Text(t('offline.new_chat')),
        ),
        const SizedBox(height: 8),
        Text(t('offline.honesty'), style: TextStyle(fontSize: 11.5, color: Flat.muted(context))),
      ],
    );
  }

  Widget _conversation(BuildContext context) {
    final t = widget.i18n.t;
    final m = widget.mesh;
    final thread = _thread!;
    final list = m.messagesIn(thread);
    return Scaffold(
      appBar: AppBar(
        leading: BackButton(onPressed: () => setState(() => _thread = null)),
        title: Text(thread == 'broadcast' ? t('offline.everyone') : thread),
      ),
      body: SafeArea(
        child: Column(children: [
          Expanded(
            child: list.isEmpty
                ? Center(child: Text(t('offline.no_messages'), style: TextStyle(color: Flat.muted(context))))
                : ListView.builder(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                    itemCount: list.length,
                    itemBuilder: (context, i) {
                      final msg = list[i];
                      final mine = msg.sender == m.deviceName;
                      return Align(
                        alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
                        child: Container(
                          margin: const EdgeInsets.symmetric(vertical: 4),
                          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
                          constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.78),
                          decoration: BoxDecoration(
                            color: mine ? const Color(0xFF0E08A3) : Theme.of(context).colorScheme.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            if (!mine)
                              Text(msg.sender, style: TextStyle(fontSize: 10.5, color: Flat.muted(context))),
                            Text(msg.body, style: TextStyle(color: mine ? Colors.white : null)),
                            const SizedBox(height: 3),
                            Row(mainAxisSize: MainAxisSize.min, children: [
                              Text(msg.createdAt.toLocal().toString().substring(11, 16),
                                  style: TextStyle(fontSize: 10, color: mine ? Colors.white70 : Flat.muted(context))),
                              const SizedBox(width: 6),
                              Text(_status(msg.status),
                                  style: TextStyle(fontSize: 10, color: mine ? Colors.white70 : _colour(msg.status))),
                            ]),
                          ]),
                        ),
                      );
                    },
                  ),
          ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
            child: Row(children: [
              Expanded(
                child: TextField(
                  controller: _chat,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => unawaited(_send(thread)),
                  decoration: InputDecoration(hintText: t('offline.type_hint'), border: const OutlineInputBorder()),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: () => unawaited(_send(thread)),
                child: const Icon(Icons.send),
              ),
            ]),
          ),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => _thread == null ? _chatList(context) : _conversation(context);
}
