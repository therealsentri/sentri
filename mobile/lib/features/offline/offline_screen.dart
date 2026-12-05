import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/i18n/i18n.dart';
import '../../core/widgets/flat.dart';
import 'offline_mesh.dart';
import 'offline_message.dart';

/// The offline message section. Honest about what each method can do: Nearby
/// (Bluetooth / Wi-Fi Direct) works here and now, SMS is the emergency rail,
/// and satellite is shown as unavailable instead of faking a send.
class OfflineScreen extends StatefulWidget {
  const OfflineScreen({super.key, required this.mesh, required this.i18n});
  final OfflineMesh mesh;
  final I18n i18n;

  @override
  State<OfflineScreen> createState() => _OfflineScreenState();
}

class _OfflineScreenState extends State<OfflineScreen> {
  final TextEditingController _text = TextEditingController();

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
    _text.dispose();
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

  Future<void> _send() async {
    final body = _text.text.trim();
    if (body.isEmpty) return;
    _text.clear();
    await widget.mesh.send(body);
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.i18n.t;
    final m = widget.mesh;
    final available = m.hasTransport;
    return FlatPage(
      title: t('offline.title'),
      subtitle: t('offline.subtitle'),
      onRefresh: m.retryPending,
      children: [
        Container(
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
            const SizedBox(height: 12),
            Row(children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () async {
                    if (m.started) await m.stop(); else await m.start();
                  },
                  icon: Icon(m.started ? Icons.power_settings_new : Icons.power),
                  label: Text(m.started ? t('offline.stop') : t('offline.start')),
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
        ),
        const SizedBox(height: 22),
        Text(t('offline.messages'), style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
        const SizedBox(height: 10),
        if (m.messages.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 18),
            child: Text(t('offline.empty'), style: TextStyle(color: Flat.muted(context))),
          )
        else
          for (final msg in m.messages)
            Container(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                border: Border.all(color: _colour(msg.status).withValues(alpha: 0.35)),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Icon(msg.isEmergency ? Icons.warning_amber_rounded : msg.isAck ? Icons.check_circle_outline : Icons.message_outlined,
                      size: 17, color: _colour(msg.status)),
                  const SizedBox(width: 8),
                  Expanded(child: Text(msg.sender.isEmpty ? msg.id : msg.sender, style: const TextStyle(fontWeight: FontWeight.w700))),
                  Text(_status(msg.status), style: TextStyle(fontSize: 11.5, color: _colour(msg.status))),
                ]),
                if (msg.body.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(msg.body),
                ],
                const SizedBox(height: 6),
                Text('${msg.createdAt.toLocal().toString().substring(0, 16)} · ${msg.hops} hop(s)',
                    style: TextStyle(fontSize: 11, color: Flat.muted(context))),
              ]),
            ),
        const SizedBox(height: 12),
        TextField(
          controller: _text,
          maxLines: 3,
          decoration: InputDecoration(
            hintText: t('offline.hint'),
            border: const OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 10),
        FilledButton.icon(
          onPressed: () => unawaited(_send()),
          icon: const Icon(Icons.send),
          label: Text(t('offline.send')),
        ),
        const SizedBox(height: 8),
        Text(t('offline.honesty'), style: TextStyle(fontSize: 11.5, color: Flat.muted(context))),
      ],
    );
  }
}
