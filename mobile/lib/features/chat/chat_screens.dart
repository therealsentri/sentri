import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data' show Uint8List;

import 'package:flutter/material.dart';
import 'package:gal/gal.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';

import '../../core/i18n/i18n.dart';
import '../../core/widgets/flat.dart';
import '../sos/guardian_badges.dart';
import 'chat_controller.dart';
import 'chat_themes.dart';

/// v85–v88: chats, the way a messenger looks and works — one screen of
/// conversations with your emergency contacts, bubbles and themes, WhatsApp
/// ticks (sent / delivered / read), edits, photos and voice notes.
///
/// How messages travel without data (the honest version):
///  - normally the message is handed to the Sentri server once, and their
///    phone takes it the moment it next connects — they never need data when
///    you write;
///  - when the server cannot be reached, the message goes out as a PLAIN SMS
///    through the phone's own SIM: no data needed on either phone, short or
///    international. That is what "Free Mode" really is, done honestly;
///  - nothing invents a delivery. Ticks are earned only.
class ChatHomeScreen extends StatefulWidget {
  const ChatHomeScreen({super.key, required this.chat, required this.i18n, this.mesh});

  final ChatController chat;
  final I18n i18n;
  final dynamic mesh;

  @override
  State<ChatHomeScreen> createState() => _ChatHomeScreenState();
}

class _ChatHomeScreenState extends State<ChatHomeScreen> {
  @override
  void initState() {
    super.initState();
    // Threads come from the CONTACT list (people, not device names);
    // refresh() builds them from the cached contacts and pulls server truth.
    unawaited(widget.chat.refresh());
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.i18n.t;
    return ListenableBuilder(
      listenable: widget.chat,
      builder: (context, _) {
        final threads = widget.chat.threadList;
        return FlatPage(
          title: t('chat.title'),
          subtitle: t('chat.free_note'),
          onRefresh: widget.chat.refresh,
          children: [
            const SizedBox(height: 6),
            if (threads.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 48),
                child: Column(children: [
                  Icon(Icons.forum_outlined, size: 44, color: Flat.muted(context)),
                  const SizedBox(height: 12),
                  Text(
                    t('chat.empty'),
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 14, height: 1.5, color: Flat.muted(context)),
                  ),
                ]),
              )
            else
              for (final thread in threads)
                _ThreadTile(
                  thread: thread,
                  i18n: widget.i18n,
                  onTap: () => _open(thread),
                ),
            const SizedBox(height: 24),
          ],
        );
      },
    );
  }

  void _open(ChatThread thread) {
    widget.chat.openThread(thread);
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => ChatConversationScreen(chat: widget.chat, thread: thread, i18n: widget.i18n),
    ));
  }
}

/// The contact's profile picture: the SAME character they wear on the
/// Emergency contacts screen (v88). Falls back to the initial circle.
Widget _chatAvatar(ChatThread thread, {double radius = 28}) {
  final badge = thread.badge.isEmpty ? null : badgeById(thread.badge);
  if (badge == null) {
    return CircleAvatar(
      radius: radius,
      child: Text(
        thread.title.isEmpty ? '?' : thread.title.characters.first.toUpperCase(),
        style: const TextStyle(fontWeight: FontWeight.w700),
      ),
    );
  }
  return CircleAvatar(radius: radius, child: GuardianAvatar(badge: badge, size: radius * 1.6));
}

/// One conversation row: their contact avatar, last message, honest state.
class _ThreadTile extends StatelessWidget {
  const _ThreadTile({required this.thread, required this.i18n, required this.onTap});

  final ChatThread thread;
  final I18n i18n;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = i18n.t;
    final last = thread.messages.isEmpty ? null : thread.messages.last;
    final pending = thread.hasPending;
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: ListTile(
        onTap: onTap,
        leading: _chatAvatar(thread),
        title: Text(
          thread.title.isEmpty ? t('chat.nearby') : thread.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
        ),
        subtitle: Row(children: [
          if (last != null && last.mine) _Ticks(last, size: 14),
          if (last != null && last.mine) const SizedBox(width: 4),
          Expanded(
            child: Text(
              last == null
                  ? t('chat.say_hello')
                  : (last.mine ? '${t('chat.you')} ${last.body}' : last.body),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13, height: 1.3, color: pending ? Flat.muted(context) : null),
            ),
          ),
        ]),
        trailing: thread.unread > 0
            ? Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(color: Theme.of(context).colorScheme.primary, borderRadius: BorderRadius.circular(99)),
                child: Text('${thread.unread}', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: Colors.white)),
              )
            : (pending
                ? Text(t('chat.sending'), style: TextStyle(fontSize: 11, color: Flat.muted(context)))
                : (last == null ? null : Text(_clock(last.at), style: TextStyle(fontSize: 11, color: Flat.muted(context))))),
      ),
    );
  }
}

/// v88: the honest tick marks. ⏱ waiting → ✓ sent → ✓✓ delivered → green ✓✓ read.
/// SMS messages stay at one tick: the carrier never confirms the landing.
class _Ticks extends StatelessWidget {
  const _Ticks(this.m, {this.size = 13});
  final ChatMessage m;
  final double size;

  @override
  Widget build(BuildContext context) {
    if (!m.delivered) return Icon(Icons.schedule, size: size, color: Flat.muted(context));
    if (m.read) {
      return Icon(Icons.done_all, size: size, color: const Color(0xFF34C759)); // green: they read it
    }
    return Icon(m.delivered ? Icons.done_all : Icons.done, size: size, color: Flat.muted(context));
  }
}

String _clock(DateTime at) {
  final h = at.hour.toString().padLeft(2, '0');
  final m = at.minute.toString().padLeft(2, '0');
  return '$h:$m';
}

/// The conversation itself: bubbles, themes, honest ticks.
class ChatConversationScreen extends StatefulWidget {
  const ChatConversationScreen({super.key, required this.chat, required this.thread, required this.i18n});

  final ChatController chat;
  final ChatThread thread;
  final I18n i18n;

  @override
  State<ChatConversationScreen> createState() => _ChatConversationScreenState();
}

class _ChatConversationScreenState extends State<ChatConversationScreen> {
  final _input = TextEditingController();
  final _focus = FocusNode();
  bool _recording = false;
  Timer? _meterTimer;
  double _voiceLevel = 0;
  final List<double> _voiceBars = List<double>.filled(24, 0.08);
  int _meterTick = 0;

  @override
  void dispose() {
    _meterTimer?.cancel();
    _input.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _startMeter() {
    _meterTimer?.cancel();
    _meterTick = 0;
    _meterTimer = Timer.periodic(const Duration(milliseconds: 90), (_) async {
      if (!_recording || !mounted) return;
      final level = await widget.chat.currentVoiceLevel();
      if (!mounted || !_recording) return;
      _meterTick++;
      setState(() {
        _voiceLevel = level;
        for (var i = 0; i < _voiceBars.length; i++) {
          // Frequency-like spectrum: low bands track the real level, upper
          // bands add a live shimmer so you can see the mic is capturing.
          final wave = 0.5 + 0.5 * math.sin((_meterTick + i * 1.7) * 0.55);
          final target = (0.06 + level * (0.45 + 0.55 * wave) * (1.0 - i / (_voiceBars.length * 1.6))).clamp(0.06, 1.0);
          _voiceBars[i] = _voiceBars[i] * 0.45 + target.toDouble() * 0.55;
        }
      });
    });
  }

  ChatThemeOption get _theme => chatThemeById(widget.chat.themeFor(widget.thread.key));

  @override
  Widget build(BuildContext context) {
    final t = widget.i18n.t;
    return ListenableBuilder(
      listenable: widget.chat,
      builder: (context, _) => Scaffold(
        appBar: AppBar(
          title: Row(children: [
            _chatAvatar(widget.thread, radius: 22),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                widget.thread.title.isEmpty ? t('chat.nearby') : widget.thread.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
              ),
            ),
          ]),
          actions: [
            IconButton(
              tooltip: t('chat.themes'),
              onPressed: _pickTheme,
              icon: const Icon(Icons.palette_outlined),
            ),
          ],
        ),
        body: Column(children: [
          // The one honest sentence about how this reaches the other phone.
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Text(
              widget.thread.contactId == null ? t('chat.nearby_only') : t('chat.free_note'),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13.5, height: 1.4, color: Flat.muted(context)),
            ),
          ),
          Expanded(
            child: Stack(children: [
              Positioned.fill(child: CustomPaint(painter: _ChatDoodlePainter(color: _theme.accent))),
              widget.thread.messages.isEmpty
                  ? Center(child: Text(t('chat.say_hello'), style: TextStyle(color: Flat.muted(context))))
                  : ListView.builder(
                      reverse: true,
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      itemCount: widget.thread.messages.length,
                      itemBuilder: (context, i) {
                        // reversed list: newest at index 0
                        final m = widget.thread.messages[widget.thread.messages.length - 1 - i];
                        return GestureDetector(
                          // v90: long-press opens the message actions (edit /
                          // delete). Deleted messages offer nothing further.
                          onLongPress: m.deleted ? null : () => _messageActions(m),
                          child: _Bubble(message: m, chat: widget.chat, theme: _theme, i18n: widget.i18n),
                        );
                      },
                    ),
            ]),
          ),
          if (_recording)
            _RecordingMeter(
              bars: _voiceBars,
              level: _voiceLevel,
              label: t('chat.recording'),
              accent: _theme.accent,
            ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
              child: Row(children: [
                IconButton(
                  tooltip: t('chat.attach'),
                  onPressed: _attach,
                  icon: const Icon(Icons.photo_outlined),
                ),
                Expanded(
                  child: TextField(
                    controller: _input,
                    focusNode: _focus,
                    minLines: 1,
                    maxLines: 4,
                    textCapitalization: TextCapitalization.sentences,
                    decoration: InputDecoration(
                      hintText: t('chat.type_hint'),
                      filled: true,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 15),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none),
                    ),
                    onChanged: (v) => setState(() {}),
                    onSubmitted: (_) => _send(),
                  ),
                ),
                const SizedBox(width: 4),
                if (_input.text.trim().isEmpty && !_recording)
                  IconButton(
                    tooltip: t('chat.record'),
                    onPressed: _toggleRecord,
                    icon: const Icon(Icons.mic_none),
                  )
                else
                  IconButton(
                    tooltip: _recording ? t('chat.record_stop') : t('chat.record'),
                    onPressed: _toggleRecord,
                    icon: Icon(_recording ? Icons.stop_circle : Icons.mic, color: _recording ? Colors.red : null),
                  ),
                const SizedBox(width: 4),
                GestureDetector(
                  onTap: _send,
                  child: CircleAvatar(
                    radius: 21,
                    backgroundColor: _theme.accent,
                    child: const Icon(Icons.send, size: 19, color: Colors.white),
                  ),
                ),
              ]),
            ),
          ),
        ]),
      ),
    );
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    if (text.isEmpty) return;
    _input.clear();
    _focus.unfocus();
    setState(() {});
    unawaited(widget.chat.send(widget.thread, text));
  }

  /// v88: attach a photo — gallery first, camera second in the sheet.
  Future<void> _attach() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.photo_library_outlined),
            title: Text(widget.i18n.t('chat.attach_gallery')),
            onTap: () => Navigator.of(sheetContext).pop('gallery'),
          ),
          ListTile(
            leading: const Icon(Icons.photo_camera_outlined),
            title: Text(widget.i18n.t('chat.attach_camera')),
            onTap: () => Navigator.of(sheetContext).pop('camera'),
          ),
        ]),
      ),
    );
    if (choice == null) return;
    final x = await ImagePicker().pickImage(
      source: choice == 'camera' ? ImageSource.camera : ImageSource.gallery,
      maxWidth: 1440,
      imageQuality: 72,
    );
    if (x == null) return;
    final bytes = await x.readAsBytes();
    if (bytes.isEmpty) return;
    unawaited(widget.chat.sendMedia(widget.thread, bytes: bytes, mime: 'image/jpeg'));
  }

  /// v88/v90: voice notes. One tap records through the phone's own microphone
  /// (MediaRecorder on the native side); the next tap stops and sends. The mic
  /// RUNTIME permission is requested here — the manifest entry alone does
  /// nothing on modern Android, which is why recording used to fail silently.
  Future<void> _toggleRecord() async {
    if (_recording) {
      _recording = false;
      _meterTimer?.cancel();
      setState(() {});
      final bytes = await widget.chat.stopVoice();
      if (bytes == null) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(widget.i18n.t('chat.no_mic'))));
        return;
      }
      unawaited(widget.chat.sendMedia(widget.thread, bytes: bytes, mime: 'audio/mp4'));
      return;
    }
    // Android 6+: the microphone needs the RUNTIME grant before MediaRecorder
    // can open it. Ask plainly; a refusal keeps the chat intact with a note.
    final mic = await Permission.microphone.request();
    if (!mic.isGranted) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(widget.i18n.t('chat.no_mic'))));
      return;
    }
    final ok = await widget.chat.startVoice();
    if (!ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(widget.i18n.t('chat.no_mic'))));
      return;
    }
    _recording = ok;
    if (ok) _startMeter();
    if (mounted) setState(() {});
  }

  /// v90: the long-press actions on a message — edit (my text messages) and
  /// delete (mine = for both phones; theirs = this phone only).
  Future<void> _messageActions(ChatMessage m) async {
    final t = widget.i18n.t;
    final canEdit = m.mine && m.mediaMime == null;
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (canEdit)
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: Text(t('chat.edit')),
              onTap: () => Navigator.of(sheetContext).pop('edit'),
            ),
          ListTile(
            leading: const Icon(Icons.delete_outline),
            title: Text(t('chat.delete')),
            onTap: () => Navigator.of(sheetContext).pop('delete'),
          ),
          ListTile(
            leading: const Icon(Icons.cancel_outlined),
            title: Text(t('cancel')),
            onTap: () => Navigator.of(sheetContext).pop(null),
          ),
        ]),
      ),
    );
    if (!mounted) return;
    if (choice == 'edit') {
      await _editMessage(m);
    } else if (choice == 'delete') {
      await widget.chat.deleteMessage(widget.thread, m);
      if (mounted) setState(() {});
    }
  }

  Future<void> _editMessage(ChatMessage m) async {
    final t = widget.i18n.t;
    final field = TextEditingController(text: m.body);
    final newText = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(t('chat.edit')),
        content: TextField(controller: field, autofocus: true, maxLines: 4),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: Text(t('cancel'))),
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(field.text), child: Text(t('save'))),
        ],
      ),
    );
    if (newText == null) return;
    await widget.chat.edit(widget.thread, m, newText);
  }

  void _pickTheme() {
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(widget.i18n.t('chat.themes'), style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
            const SizedBox(height: 14),
            Wrap(
              spacing: 14,
              runSpacing: 14,
              children: [
                for (final theme in kChatThemes)
                  GestureDetector(
                    onTap: () {
                      widget.chat.setTheme(widget.thread.key, theme.id);
                      Navigator.of(sheetContext).pop();
                    },
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: LinearGradient(colors: theme.mine),
                          border: Border.all(
                            color: widget.chat.themeFor(widget.thread.key) == theme.id ? Colors.white : Colors.transparent,
                            width: 2.5,
                          ),
                        ),
                        child: widget.chat.themeFor(widget.thread.key) == theme.id
                            ? const Icon(Icons.check, color: Colors.white, size: 20)
                            : null,
                      ),
                      const SizedBox(height: 4),
                    ]),
                  ),
              ],
            ),
          ]),
        ),
      ),
    );
  }
}

/// One bubble. Mine wears the conversation theme's gradient; theirs is the
/// calm surface colour. The ticks under my bubbles are earned, never assumed.
class _Bubble extends StatelessWidget {
  const _Bubble({required this.message, required this.chat, required this.theme, required this.i18n});

  final ChatMessage message;
  final ChatController chat;
  final ChatThemeOption theme;
  final I18n i18n;

  @override
  Widget build(BuildContext context) {
    final t = i18n.t;
    final mine = message.mine;
    // v90: a withdrawn message is a quiet tombstone — no body, no media, no ticks.
    if (message.deleted) {
      return Align(
        alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 4),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: Colors.grey.withValues(alpha: 0.18),
            borderRadius: BorderRadius.circular(18),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.block_outlined, size: 13, color: Flat.muted(context)),
            const SizedBox(width: 6),
            Text(t('chat.deleted'), style: TextStyle(fontSize: 13, fontStyle: FontStyle.italic, color: Flat.muted(context))),
          ]),
        ),
      );
    }
    final content = <Widget>[
      if (message.mediaMime != null) ...[
        if ((message.mediaMime ?? '').startsWith('image/'))
          _PhotoBubble(m: message, chat: chat)
        else
          _VoiceBubble(m: message, chat: chat, accent: mine ? Colors.white : Theme.of(context).colorScheme.primary),
      ],
      if (message.body.isNotEmpty)
        Text(
          message.body,
          style: const TextStyle(fontSize: 17, height: 1.4, color: Colors.white),
        ),
      Row(mainAxisSize: MainAxisSize.min, children: [
        if (message.edited) ...[
          Text(t('chat.edited'), style: TextStyle(fontSize: 10, fontStyle: FontStyle.italic, color: Colors.white.withValues(alpha: 0.7))),
          const SizedBox(width: 4),
        ],
        Text(_clock(message.at), style: TextStyle(fontSize: 10, color: Colors.white.withValues(alpha: 0.75))),
        if (mine) ...[
          const SizedBox(width: 4),
          _Ticks(message, size: 13),
        ],
      ]),
      if (mine && !message.delivered && (message.note ?? '').isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.info_outline, size: 11, color: Colors.white.withValues(alpha: 0.85)),
            const SizedBox(width: 4),
            Flexible(child: Text(message.note!, style: const TextStyle(fontSize: 10, color: Colors.white, fontStyle: FontStyle.italic))),
          ]),
        ),
    ];
    final bubble = Container(
      constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.84),
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 13),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.only(
          topLeft: const Radius.circular(18),
          topRight: const Radius.circular(18),
          bottomLeft: Radius.circular(mine ? 18 : 5),
          bottomRight: Radius.circular(mine ? 5 : 18),
        ),
        gradient: mine ? LinearGradient(colors: [theme.mine.first, darken(theme.mine.last)]) : LinearGradient(colors: theme.theirs),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: content),
    );
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: bubble,
      ),
    );
  }
}

Color darken(Color c, [double amount = 0.35]) {
  return Color.fromRGBO(
    (c.r * 255 * (1 - amount)).round(),
    (c.g * 255 * (1 - amount)).round(),
    (c.b * 255 * (1 - amount)).round(),
    1,
  );
}

/// v92: a photo attached to the message. The bytes are fetched through the
/// app's own authenticated API (or from the local outbox), then shown from
/// memory. A raw network image URL with headers used to fail on some phones and
/// left a blank bubble; from memory it cannot.
class _PhotoBubble extends StatefulWidget {
  const _PhotoBubble({required this.m, required this.chat});

  final ChatMessage m;
  final ChatController chat;

  @override
  State<_PhotoBubble> createState() => _PhotoBubbleState();
}

class _PhotoBubbleState extends State<_PhotoBubble> {
  late Future<List<int>?> _future;

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  Future<List<int>?> _load() async {
    final b64 = widget.m.mediaB64;
    if (b64 != null && b64.isNotEmpty) {
      try {
        return base64Decode(b64);
      } catch (_) {}
    }
    return widget.chat.api.fetchChatMedia(widget.m.id);
  }

  Widget _box(Widget child) => Container(
        width: 220,
        height: 170,
        color: Colors.black26,
        alignment: Alignment.center,
        child: child,
      );

  Future<void> _open(List<int> bytes) async {
    final tag = 'chat-photo-${widget.m.id}';
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => _PhotoViewer(bytes: Uint8List.fromList(bytes), name: 'sentri-${widget.m.id}.jpg', heroTag: tag),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: FutureBuilder<List<int>?>(
          future: _future,
          builder: (context, snap) {
            if (snap.connectionState != ConnectionState.done) {
              return _box(const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)));
            }
            final bytes = snap.data;
            if (bytes == null || bytes.isEmpty) {
              return _box(Column(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.image_not_supported_outlined, color: Colors.white70, size: 28),
                TextButton(
                  onPressed: () => setState(() => _future = _load()),
                  child: const Text('Tap to load photo', style: TextStyle(fontSize: 11, color: Colors.white70)),
                ),
              ]));
            }
            return GestureDetector(
              onTap: () => unawaited(_open(bytes)),
              child: Hero(
                tag: 'chat-photo-${widget.m.id}',
                child: Image.memory(
                  Uint8List.fromList(bytes),
                  fit: BoxFit.cover,
                  width: 220,
                  height: 170,
                  errorBuilder: (_, __, ___) => _box(const Icon(Icons.image_not_supported_outlined, color: Colors.white70, size: 28)),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _PhotoViewer extends StatelessWidget {
  const _PhotoViewer({required this.bytes, required this.name, required this.heroTag});
  final Uint8List bytes;
  final String name;
  final String heroTag;

  Future<void> _save(BuildContext context) async {
    try {
      await Gal.putImageBytes(bytes, name: name);
      if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Photo saved to gallery')));
    } catch (e) {
      if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not save photo: $e')));
    }
  }

  Future<void> _share(BuildContext context) async {
    try {
      final dir = await getTemporaryDirectory();
      final file = File('${dir.path}/$name');
      await file.writeAsBytes(bytes, flush: true);
      await Share.shareXFiles([XFile(file.path)], text: 'Sentri photo');
    } catch (e) {
      if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not share photo: $e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Photo'),
        actions: [
          IconButton(icon: const Icon(Icons.download_rounded), tooltip: 'Save', onPressed: () => unawaited(_save(context))),
          IconButton(icon: const Icon(Icons.share_rounded), tooltip: 'Share', onPressed: () => unawaited(_share(context))),
        ],
      ),
      body: Center(
        child: InteractiveViewer(
          minScale: 0.8,
          maxScale: 5,
          child: Hero(tag: heroTag, child: Image.memory(bytes, fit: BoxFit.contain)),
        ),
      ),
    );
  }
}

/// v88: a voice note. Plays straight from the server (video_player handles
/// plain audio files too), so no download-to-disk dance is needed.
class _VoiceBubble extends StatefulWidget {
  const _VoiceBubble({required this.m, required this.chat, required this.accent});

  final ChatMessage m;
  final ChatController chat;
  final Color accent;

  @override
  State<_VoiceBubble> createState() => _VoiceBubbleState();
}

class _VoiceBubbleState extends State<_VoiceBubble> {
  VideoPlayerController? _player;
  File? _file;
  late Future<List<int>?> _future;
  String? _problem;

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  Future<List<int>?> _load() async {
    final b64 = widget.m.mediaB64;
    if (b64 != null && b64.isNotEmpty) {
      try {
        return base64Decode(b64);
      } catch (_) {}
    }
    return widget.chat.api.fetchChatMedia(widget.m.id);
  }

  @override
  void dispose() {
    unawaited(_disposePlayer());
    final f = _file;
    if (f != null) unawaited(f.delete().catchError((_) => f));
    super.dispose();
  }

  Future<void> _disposePlayer() async {
    final p = _player;
    _player = null;
    try {
      await p?.dispose();
    } catch (_) {}
  }

  Future<void> _toggle() async {
    if (_player != null) {
      await _disposePlayer();
      if (mounted) setState(() {});
      return;
    }
    _problem = null;
    try {
      // A LOCAL file gives the player a real duration (streaming the URL used
      // to show 0:00 when the host could not serve byte ranges).
      var file = _file;
      if (file == null || !await file.exists()) {
        final bytes = await _future;
        if (bytes == null || bytes.isEmpty) {
          _problem = 'voice note unavailable - tap to retry';
          if (mounted) setState(() {});
          return;
        }
        file = File('${Directory.systemTemp.path}/sentri-voice-${widget.m.id.replaceAll(RegExp(r'[^A-Za-z0-9]'), '_')}.m4a');
        await file.writeAsBytes(bytes, flush: true);
        _file = file;
      }
      final p = VideoPlayerController.file(file);
      await p.initialize();
      _player = p;
      await p.play();
      p.addListener(() {
        if (!mounted) return;
        if (!p.value.isInitialized) return;
        if (p.value.duration > Duration.zero && p.value.position >= p.value.duration && !p.value.isPlaying) {
          unawaited(_disposePlayer());
        }
        setState(() {});
      });
      if (mounted) setState(() {});
    } catch (e) {
      _problem = 'voice note could not be played - tap to retry';
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final playing = _player?.value.isInitialized == true && _player!.value.isPlaying;
    final pos = _player?.value.position ?? Duration.zero;
    final total = _player?.value.duration ?? Duration.zero;
    final played = total > Duration.zero ? pos.inMilliseconds / total.inMilliseconds : 0.0;
    // v90p: WhatsApp-style voice note — a round play button, a waveform that
    // fills as it plays, and the length on the right. No label, no chrome.
    const bars = <double>[5, 9, 13, 7, 15, 11, 6, 14, 9, 12, 6, 13, 10, 5, 12, 8, 11, 5, 14, 9];
    return Padding(
      padding: const EdgeInsets.only(top: 2, bottom: 4),
      child: SizedBox(
        width: 210,
        child: Row(children: [
          GestureDetector(
            onTap: () {
              if (_problem != null) {
                _file = null;
                _problem = null;
                setState(() => _future = _load());
                return;
              }
              unawaited(_toggle());
            },
            child: Icon(playing ? Icons.pause_circle_filled : Icons.play_circle_fill, size: 30, color: widget.accent),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                for (var i = 0; i < bars.length; i++)
                  Container(
                    width: 3,
                    height: bars[i],
                    decoration: BoxDecoration(
                      color: widget.accent.withValues(alpha: (i + 1) / bars.length <= played ? 1.0 : 0.45),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              _problem ?? (total > Duration.zero ? _clockFmt(total) : _clockFmt(pos)),
              maxLines: 2,
              style: TextStyle(fontSize: 10, color: Colors.white.withValues(alpha: 0.75)),
            ),
          ),
        ]),
      ),
    );
  }

  static String _clockFmt(Duration d) => '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';
}

class _ChatDoodlePainter extends CustomPainter {
  _ChatDoodlePainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color.withValues(alpha: 0.06)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;
    final fill = Paint()
      ..color = color.withValues(alpha: 0.035)
      ..style = PaintingStyle.fill;
    final rnd = math.Random(7); // stable pattern
    for (var i = 0; i < 28; i++) {
      final x = rnd.nextDouble() * size.width;
      final y = rnd.nextDouble() * size.height;
      final s = 10.0 + rnd.nextDouble() * 18.0;
      final kind = i % 5;
      switch (kind) {
        case 0:
          canvas.drawCircle(Offset(x, y), s * 0.45, paint);
        case 1:
          final path = Path()
            ..moveTo(x, y + s * 0.25)
            ..cubicTo(x - s * 0.5, y - s * 0.1, x - s * 0.25, y - s * 0.55, x, y - s * 0.2)
            ..cubicTo(x + s * 0.25, y - s * 0.55, x + s * 0.5, y - s * 0.1, x, y + s * 0.25)
            ..close();
          canvas.drawPath(path, paint);
        case 2:
          final path = Path();
          for (var k = 0; k < 5; k++) {
            final a = -math.pi / 2 + k * (math.pi * 2 / 5);
            final r = k.isEven ? s * 0.45 : s * 0.2;
            final px = x + math.cos(a) * r;
            final py = y + math.sin(a) * r;
            if (k == 0) { path.moveTo(px, py); } else { path.lineTo(px, py); }
          }
          path.close();
          canvas.drawPath(path, paint);
        case 3:
          final r = RRect.fromRectAndRadius(Rect.fromCenter(center: Offset(x, y), width: s, height: s * 0.7), const Radius.circular(6));
          canvas.drawRRect(r, paint);
          canvas.drawCircle(Offset(x - s * 0.2, y), 1.5, fill);
          canvas.drawCircle(Offset(x, y), 1.5, fill);
          canvas.drawCircle(Offset(x + s * 0.2, y), 1.5, fill);
        default:
          canvas.drawLine(Offset(x - s * 0.3, y), Offset(x + s * 0.3, y), paint);
          canvas.drawLine(Offset(x, y - s * 0.3), Offset(x, y + s * 0.3), paint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _ChatDoodlePainter oldDelegate) => oldDelegate.color != color;
}

/// Live sound-frequency meter shown while recording a voice note. Heights come
/// from the phone's actual microphone level (MediaRecorder.maxAmplitude); when
/// the device cannot report a level the bars stay calm instead of faking sound.
class _RecordingMeter extends StatelessWidget {
  const _RecordingMeter({required this.bars, required this.level, required this.label, required this.accent});
  final List<double> bars;
  final double level;
  final String label;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.fromLTRB(14, 2, 14, 6),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: Flat.card(context),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: Colors.red.withValues(alpha: 0.45)),
      ),
      child: Row(children: [
        Container(
          width: 10, height: 10,
          decoration: BoxDecoration(shape: BoxShape.circle, color: Colors.red,
              boxShadow: [BoxShadow(color: Colors.red.withValues(alpha: 0.4 + 0.4 * level), blurRadius: 10)]),
        ),
        const SizedBox(width: 10),
        Text(label, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700)),
        const SizedBox(width: 12),
        Expanded(
          child: SizedBox(
            height: 30,
            child: Row(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.center, children: [
              for (var i = 0; i < bars.length; i++)
                AnimatedContainer(
                  duration: const Duration(milliseconds: 80),
                  curve: Curves.easeOut,
                  width: 3.2,
                  height: (4 + bars[i] * 24).clamp(4.0, 28.0).toDouble(),
                  margin: const EdgeInsets.symmetric(horizontal: 1.6),
                  decoration: BoxDecoration(color: accent, borderRadius: BorderRadius.circular(3)),
                ),
            ]),
          ),
        ),
      ]),
    );
  }
}
