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
import 'doodle_screen.dart';

/// Dark WhatsApp-style conversation palette. Header and input bar stay solid
/// #202C33 so contrast holds over any wallpaper.
const Color _kChatCanvas = Color(0xFF111B21);
const Color _kChatBar = Color(0xFF202C33);
const Color _kChatField = Color(0xFF2A3942);
const Color _kChatOutgoing = Color(0xFF005C4B);
const Color _kChatIncoming = Color(0xFF202C33);
const Color _kChatBlue = Color(0xFF0084FF);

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
                  onLongPress: () => _confirmDelete(thread),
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

  Future<void> _confirmDelete(ChatThread thread) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete chat?'),
        content: Text('Delete the entire chat with ${thread.title.isEmpty ? 'this contact' : thread.title} from this phone?'),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Flat.danger),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Delete chat'),
          ),
        ],
      ),
    );
    if (ok == true) await widget.chat.deleteThread(thread);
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
  const _ThreadTile({required this.thread, required this.i18n, required this.onTap, this.onLongPress});

  final ChatThread thread;
  final I18n i18n;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final t = i18n.t;
    final last = thread.messages.isEmpty ? null : thread.messages.last;
    final pending = thread.hasPending;
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: ListTile(
        onTap: onTap,
        onLongPress: onLongPress,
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
  const _Ticks(this.m, {this.size = 13, this.color});
  final ChatMessage m;
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = color ?? Flat.muted(context);
    if (!m.delivered) return Icon(Icons.schedule, size: size, color: c);
    if (m.read) {
      return Icon(Icons.done_all, size: size, color: const Color(0xFF53BDEB)); // blue: they read it
    }
    return Icon(Icons.done_all, size: size, color: c);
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
  bool _noteExpanded = false;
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

  Future<void> _confirmDeleteConversation(BuildContext ctx) async {
    final ok = await showDialog<bool>(
      context: ctx,
      builder: (c) => AlertDialog(
        title: const Text('Delete chat?'),
        content: Text('Delete the entire chat with ${widget.thread.title.isEmpty ? 'this contact' : widget.thread.title} from this phone?'),
        actions: [
          TextButton(onPressed: () => Navigator.of(c).pop(false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Flat.danger),
            onPressed: () => Navigator.of(c).pop(true),
            child: const Text('Delete chat'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final thread = widget.thread;
    Navigator.of(ctx).pop();
    await widget.chat.deleteThread(thread);
  }

  ChatThemeOption get _theme => chatThemeById(widget.chat.themeFor(widget.thread.key));

  @override
  Widget build(BuildContext context) {
    final t = widget.i18n.t;
    final hasText = _input.text.trim().isNotEmpty;
    return ListenableBuilder(
      listenable: widget.chat,
      builder: (context, _) {
        final bg = widget.chat.backgroundFor(widget.thread.key);
        return Scaffold(
        backgroundColor: _kChatCanvas,
        appBar: AppBar(
          backgroundColor: _kChatBar,
          foregroundColor: Colors.white,
          elevation: 0,
          titleSpacing: 4,
          title: Row(children: [
            _chatAvatar(widget.thread, radius: 20),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                widget.thread.title.isEmpty ? t('chat.nearby') : widget.thread.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: Colors.white),
              ),
            ),
          ]),
          actions: [
            IconButton(
              tooltip: t('chat.themes'),
              onPressed: () => unawaited(_pickTheme()),
              icon: const Icon(Icons.palette_outlined),
            ),
            PopupMenuButton<String>(
              tooltip: 'Chat options',
              onSelected: (v) async {
                if (v == 'delete') await _confirmDeleteConversation(context);
              },
              itemBuilder: (_) => const [
                PopupMenuItem<String>(value: 'delete', child: Row(children: [
                  Icon(Icons.delete_outline, size: 18, color: Colors.red),
                  SizedBox(width: 10),
                  Text('Delete chat'),
                ])),
              ],
            ),
          ],
        ),
        body: Column(children: [
          // One compact, expandable line about how this reaches the other phone.
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => _noteExpanded = !_noteExpanded),
            child: Container(
              width: double.infinity,
              color: _kChatBar,
              padding: const EdgeInsets.fromLTRB(14, 5, 12, 5),
              child: Row(children: [
                Icon(Icons.info_outline, size: 14, color: Colors.white.withValues(alpha: 0.6)),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    widget.thread.contactId == null ? t('chat.nearby_only') : t('chat.free_note'),
                    maxLines: _noteExpanded ? null : 1,
                    overflow: _noteExpanded ? null : TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, height: 1.35, color: Colors.white.withValues(alpha: 0.72)),
                  ),
                ),
                Icon(_noteExpanded ? Icons.expand_less : Icons.expand_more, size: 16, color: Colors.white.withValues(alpha: 0.6)),
              ]),
            ),
          ),
          Expanded(
            child: Stack(children: [
              _ChatBackgroundView(background: bg),
              widget.thread.messages.isEmpty
                  ? Center(
                      child: Text(
                        t('chat.say_hello'),
                        style: TextStyle(fontSize: 14, color: Colors.white.withValues(alpha: 0.6)),
                      ),
                    )
                  : ListView.builder(
                      reverse: true,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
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
          Container(
            color: _kChatBar,
            child: SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
                child: Row(children: [
                  IconButton(
                    tooltip: t('chat.attach'),
                    onPressed: () => unawaited(_attach()),
                    icon: const Icon(Icons.photo_outlined, color: Colors.white70),
                  ),
                  Expanded(
                    child: TextField(
                      controller: _input,
                      focusNode: _focus,
                      minLines: 1,
                      maxLines: 4,
                      cursorColor: _kChatBlue,
                      textCapitalization: TextCapitalization.sentences,
                      style: const TextStyle(fontSize: 16, color: Colors.white),
                      decoration: InputDecoration(
                        hintText: t('chat.type_hint'),
                        hintStyle: TextStyle(color: Colors.white.withValues(alpha: 0.5)),
                        filled: true,
                        fillColor: _kChatField,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none),
                        enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none),
                        focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none),
                      ),
                      onChanged: (v) => setState(() {}),
                      onSubmitted: (_) => _send(),
                    ),
                  ),
                  const SizedBox(width: 4),
                  IconButton(
                    tooltip: _recording ? t('chat.record_stop') : t('chat.record'),
                    onPressed: () => unawaited(_toggleRecord()),
                    icon: Icon(
                      _recording ? Icons.stop_circle : Icons.mic_none,
                      color: _recording ? Colors.redAccent : Colors.white70,
                    ),
                  ),
                  const SizedBox(width: 4),
                  GestureDetector(
                    onTap: _recording || !hasText ? null : _send,
                    child: CircleAvatar(
                      radius: 22,
                      backgroundColor: _kChatBlue.withValues(alpha: _recording || !hasText ? 0.45 : 1.0),
                      child: const Icon(Icons.send, size: 19, color: Colors.white),
                    ),
                  ),
                ]),
              ),
            ),
          ),
        ]),
      );
      },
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

  /// v99: tabbed style sheet — bubble Themes, chat Wallpaper, and Draw.
  Future<void> _pickTheme() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: _kChatBar,
      isScrollControlled: true,
      builder: (sheetContext) => _ChatStyleSheet(
        chat: widget.chat,
        thread: widget.thread,
        i18n: widget.i18n,
        onOpenDoodle: () => Navigator.of(sheetContext).pop('doodle'),
      ),
    );
    if (!mounted || choice != 'doodle') return;
    await _openDoodle();
  }

  Future<void> _openDoodle() async {
    final result = await Navigator.of(context).push<DoodleResult>(
      MaterialPageRoute<DoodleResult>(builder: (_) => const DoodleScreen()),
    );
    if (!mounted || result == null) return;
    if (result.action == 'background') {
      final path = result.path;
      if (path == null || path.isEmpty) return;
      widget.chat.setBackground(
        widget.thread.key,
        ChatBackground(
          type: 'doodle',
          color: _kChatCanvas,
          imagePath: path,
          dim: 0.2,
          tiled: true,
        ),
      );
    } else if (result.action == 'send') {
      unawaited(widget.chat.sendMedia(widget.thread, bytes: result.bytes, mime: 'image/png'));
    }
  }
}

/// Renders the chosen chat wallpaper behind the messages: solid dark colour,
/// faint doodle pattern, or a saved photo/doodle PNG (tiled or centred) with
/// an optional dim scrim.
class _ChatBackgroundView extends StatelessWidget {
  const _ChatBackgroundView({required this.background});

  final ChatBackground background;

  @override
  Widget build(BuildContext context) {
    final path = background.imagePath;
    return Positioned.fill(
      child: ColoredBox(
        color: background.color,
        child: Stack(children: [
          if (path != null && path.isNotEmpty)
            DecoratedBox(
              decoration: BoxDecoration(
                image: DecorationImage(
                  image: FileImage(File(path)),
                  fit: background.tiled ? null : BoxFit.cover,
                  repeat: background.tiled ? ImageRepeat.repeat : ImageRepeat.noRepeat,
                  scale: background.tiled ? 2.0 : 1.0,
                ),
              ),
            )
          else if (background.type == 'doodle')
            CustomPaint(painter: _ChatDoodlePainter(color: Colors.white)),
          if (background.dim > 0)
            ColoredBox(color: Colors.black.withValues(alpha: background.dim.clamp(0.0, 0.85).toDouble())),
        ]),
      ),
    );
  }
}

/// The tabbed Themes / Wallpaper / Draw palette sheet.
class _ChatStyleSheet extends StatefulWidget {
  const _ChatStyleSheet({
    required this.chat,
    required this.thread,
    required this.i18n,
    required this.onOpenDoodle,
  });

  final ChatController chat;
  final ChatThread thread;
  final I18n i18n;
  final VoidCallback onOpenDoodle;

  @override
  State<_ChatStyleSheet> createState() => _ChatStyleSheetState();
}

class _ChatStyleSheetState extends State<_ChatStyleSheet> {
  bool _pickingPhoto = false;

  ChatBackground get _bg => widget.chat.backgroundFor(widget.thread.key);

  void _set(ChatBackground next) => widget.chat.setBackground(widget.thread.key, next);

  Future<void> _pickPhoto() async {
    if (_pickingPhoto) return;
    setState(() => _pickingPhoto = true);
    try {
      final x = await ImagePicker().pickImage(source: ImageSource.gallery, maxWidth: 1440, imageQuality: 72);
      if (x == null) return;
      final bytes = await x.readAsBytes();
      if (bytes.isEmpty) return;
      final dir = await getApplicationSupportDirectory();
      final file = File('${dir.path}/sentri-chat-wallpaper-${DateTime.now().millisecondsSinceEpoch}.jpg');
      await file.writeAsBytes(bytes, flush: true);
      if (!mounted) return;
      _set(ChatBackground(
        type: 'image',
        color: _kChatCanvas,
        imagePath: file.path,
        dim: 0.35,
        tiled: false,
      ));
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not load that photo')));
      }
    } finally {
      if (mounted) setState(() => _pickingPhoto = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bg = _bg;
    final hasImage = (bg.imagePath ?? '').isNotEmpty;
    return SafeArea(
      child: DefaultTabController(
        length: 3,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const TabBar(
            labelColor: Colors.white,
            unselectedLabelColor: Colors.white60,
            indicatorColor: _kChatBlue,
            tabs: [
              Tab(text: 'Themes'),
              Tab(text: 'Wallpaper'),
              Tab(text: 'Draw'),
            ],
          ),
          SizedBox(
            height: 286,
            child: TabBarView(children: [
              // Themes: the eight bubble gradient themes.
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 14, 18, 18),
                child: Wrap(
                  spacing: 16,
                  runSpacing: 16,
                  children: [
                    for (final theme in kChatThemes)
                      GestureDetector(
                        onTap: () {
                          widget.chat.setTheme(widget.thread.key, theme.id);
                          Navigator.of(context).pop();
                        },
                        child: Column(mainAxisSize: MainAxisSize.min, children: [
                          Container(
                            width: 46,
                            height: 46,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              gradient: LinearGradient(colors: theme.mine.length > 1 ? theme.mine : [theme.mine.first, theme.mine.first]),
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
              ),
              // Wallpaper: dark swatches, doodle pattern, photo, dim, reset.
              ListView(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                children: [
                  Wrap(
                    spacing: 12,
                    runSpacing: 12,
                    children: [
                      for (final option in kChatBackgrounds)
                        GestureDetector(
                          onTap: () => _set(option),
                          child: Container(
                            width: 46,
                            height: 46,
                            decoration: BoxDecoration(
                              color: option.color,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: bg == option ? _kChatBlue : Colors.white24,
                                width: bg == option ? 2.5 : 1,
                              ),
                            ),
                            child: option.type == 'doodle'
                                ? Icon(Icons.draw_outlined, size: 20, color: bg == option ? _kChatBlue : Colors.white70)
                                : (bg == option ? const Icon(Icons.check, color: Colors.white, size: 20) : null),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _pickingPhoto ? null : () => unawaited(_pickPhoto()),
                        icon: const Icon(Icons.photo_library_outlined, size: 18),
                        label: const Text('Choose photo'),
                        style: OutlinedButton.styleFrom(foregroundColor: Colors.white, side: const BorderSide(color: Colors.white30)),
                      ),
                    ),
                    const SizedBox(width: 8),
                    TextButton.icon(
                      onPressed: () => _set(kDefaultChatBackground),
                      icon: const Icon(Icons.restart_alt, size: 18),
                      label: const Text('Reset'),
                      style: TextButton.styleFrom(foregroundColor: Colors.white70),
                    ),
                  ]),
                  const SizedBox(height: 6),
                  Row(children: [
                    Text('Dim', style: TextStyle(fontSize: 13, color: Colors.white.withValues(alpha: 0.8))),
                    Expanded(
                      child: Slider(
                        value: bg.dim.clamp(0.0, 0.85).toDouble(),
                        min: 0,
                        max: 0.85,
                        onChanged: (v) => _set(bg.copyWith(dim: v.clamp(0.0, 0.85).toDouble())),
                      ),
                    ),
                  ]),
                  if (hasImage) ...[
                    Row(children: [
                      const Text('Fit', style: TextStyle(fontSize: 13, color: Colors.white70)),
                      const SizedBox(width: 12),
                      ChoiceChip(
                        label: const Text('Centered'),
                        selected: !bg.tiled,
                        onSelected: (_) => _set(bg.copyWith(tiled: false)),
                      ),
                      const SizedBox(width: 8),
                      ChoiceChip(
                        label: const Text('Tiled'),
                        selected: bg.tiled,
                        onSelected: (_) => _set(bg.copyWith(tiled: true)),
                      ),
                    ]),
                  ],
                ],
              ),
              // Draw: jump to the full-screen doodle pad.
              Padding(
                padding: const EdgeInsets.all(20),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.draw_outlined, size: 44, color: _kChatBlue),
                  const SizedBox(height: 12),
                  const Text(
                    'Draw your own chat wallpaper, or send a doodle as a photo.',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 14, color: Colors.white70, height: 1.45),
                  ),
                  const SizedBox(height: 18),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: widget.onOpenDoodle,
                      icon: const Icon(Icons.brush),
                      label: const Text('Open doodle pad'),
                      style: FilledButton.styleFrom(backgroundColor: _kChatBlue, foregroundColor: Colors.white),
                    ),
                  ),
                ]),
              ),
            ]),
          ),
        ]),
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
            color: Colors.white.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(18),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.block_outlined, size: 13, color: Colors.white.withValues(alpha: 0.7)),
            const SizedBox(width: 6),
            Text(t('chat.deleted'), style: TextStyle(fontSize: 13, fontStyle: FontStyle.italic, color: Colors.white.withValues(alpha: 0.7))),
          ]),
        ),
      );
    }
    final meta = Row(mainAxisSize: MainAxisSize.min, children: [
      if (message.edited) ...[
        Text(t('chat.edited'), style: TextStyle(fontSize: 10, fontStyle: FontStyle.italic, color: Colors.white.withValues(alpha: 0.72))),
        const SizedBox(width: 4),
      ],
      Text(_clock(message.at), style: TextStyle(fontSize: 10, color: Colors.white.withValues(alpha: 0.72))),
      if (mine) ...[
        const SizedBox(width: 4),
        _Ticks(message, size: 13, color: Colors.white.withValues(alpha: 0.72)),
      ],
    ]);
    final content = <Widget>[
      if (message.mediaMime != null) ...[
        if ((message.mediaMime ?? '').startsWith('image/'))
          _PhotoBubble(m: message, chat: chat)
        else
          _VoiceBubble(m: message, chat: chat, accent: mine ? Colors.white : _kChatBlue),
      ],
      if (message.body.isNotEmpty)
        RichText(
          text: TextSpan(
            style: const TextStyle(fontSize: 16, height: 1.4, color: Colors.white),
            children: [
              TextSpan(text: message.body),
              const WidgetSpan(child: SizedBox(width: 8)),
              WidgetSpan(
                alignment: PlaceholderAlignment.baseline,
                baseline: TextBaseline.alphabetic,
                child: meta,
              ),
            ],
          ),
        )
      else
        Align(alignment: Alignment.centerRight, child: meta),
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
      constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.80),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: theme.flat ? (mine ? _kChatOutgoing : _kChatIncoming) : null,
        borderRadius: BorderRadius.only(
          topLeft: const Radius.circular(18),
          topRight: const Radius.circular(18),
          bottomLeft: Radius.circular(mine ? 18 : 4),
          bottomRight: Radius.circular(mine ? 4 : 18),
        ),
        gradient: theme.flat
            ? null
            : (mine
                ? LinearGradient(colors: [theme.mine.first, darken(theme.mine.last)])
                : LinearGradient(colors: theme.theirs)),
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
    final ext = (widget.m.mediaMime ?? '').contains('png') ? 'png' : 'jpg';
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => _PhotoViewer(bytes: Uint8List.fromList(bytes), name: 'sentri-${widget.m.id}.$ext', heroTag: tag),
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
        color: _kChatField,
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
        Text(label, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Colors.white)),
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
