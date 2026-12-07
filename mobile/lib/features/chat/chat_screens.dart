import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/i18n/i18n.dart';
import '../../core/widgets/flat.dart';
import '../offline/offline_mesh.dart';
import '../offline/offline_screen.dart';
import 'chat_controller.dart';
import 'chat_themes.dart';

/// v85: chats, the way a messenger looks and works — one screen of
/// conversations with your emergency contacts (and any phone nearby), bubbles
/// and themes like Messenger, and delivery ticks that only ever tell the truth.
///
/// How messages travel without data (the honest version of Free Mode):
///  - the message is handed to the Sentri server once, and their phone takes
///    it the moment it next connects — they never need data when you write;
///  - nearby, BOTH phones can be fully offline: the message rides
///    Bluetooth/Wi-Fi Direct and is marked delivered on real receipt.
class ChatHomeScreen extends StatefulWidget {
  const ChatHomeScreen({super.key, required this.chat, required this.i18n, this.mesh});

  final ChatController chat;
  final I18n i18n;
  final OfflineMesh? mesh;

  @override
  State<ChatHomeScreen> createState() => _ChatHomeScreenState();
}

class _ChatHomeScreenState extends State<ChatHomeScreen> {
  @override
  void initState() {
    super.initState();
    // v86: threads come from the CONTACT list (people, not device names);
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
            if (widget.mesh != null)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
                    builder: (_) => OfflineScreen(mesh: widget.mesh!, i18n: widget.i18n),
                  )),
                  icon: const Icon(Icons.bluetooth_searching, size: 18),
                  label: Text(t('chat.nearby'), style: const TextStyle(fontSize: 13)),
                ),
              ),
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
                  theme: chatThemeById(widget.chat.themeFor(thread.key)),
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

/// One conversation row: theme-coloured avatar, last message, honest state.
class _ThreadTile extends StatelessWidget {
  const _ThreadTile({required this.thread, required this.theme, required this.i18n, required this.onTap});

  final ChatThread thread;
  final ChatThemeOption theme;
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
        leading: CircleAvatar(
          radius: 22,
          backgroundColor: theme.accent,
          child: Text(
            thread.title.isEmpty ? '?' : thread.title.characters.first.toUpperCase(),
            style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700),
          ),
        ),
        title: Text(
          thread.title.isEmpty ? t('chat.nearby') : thread.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
        ),
        subtitle: Row(children: [
          if (last != null && last.mine && last.delivered) ...[
            Icon(last.nearby ? Icons.bluetooth_connected : Icons.done_all, size: 14, color: theme.accent),
            const SizedBox(width: 4),
          ],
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
                decoration: BoxDecoration(color: theme.accent, borderRadius: BorderRadius.circular(99)),
                child: Text('${thread.unread}', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: Colors.white)),
              )
            : (pending
                ? Text(t('chat.sending'), style: TextStyle(fontSize: 11, color: Flat.muted(context)))
                : (last == null ? null : Text(_clock(last.at), style: TextStyle(fontSize: 11, color: Flat.muted(context))))),
      ),
    );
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

  @override
  void dispose() {
    _input.dispose();
    _focus.dispose();
    super.dispose();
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
            CircleAvatar(
              radius: 16,
              backgroundColor: _theme.accent,
              child: Text(
                widget.thread.title.isEmpty ? '?' : widget.thread.title.characters.first.toUpperCase(),
                style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w700),
              ),
            ),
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
              style: TextStyle(fontSize: 12, height: 1.4, color: Flat.muted(context)),
            ),
          ),
          Expanded(
            child: widget.thread.messages.isEmpty
                ? Center(child: Text(t('chat.say_hello'), style: TextStyle(color: Flat.muted(context))))
                : ListView.builder(
                    reverse: true,
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    itemCount: widget.thread.messages.length,
                    itemBuilder: (context, i) {
                      // reversed list: newest at index 0
                      final m = widget.thread.messages[widget.thread.messages.length - 1 - i];
                      return _Bubble(message: m, theme: _theme, i18n: widget.i18n);
                    },
                  ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
              child: Row(children: [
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
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none),
                    ),
                    onSubmitted: (_) => _send(),
                  ),
                ),
                const SizedBox(width: 8),
                GestureDetector(
                  onTap: _send,
                  child: CircleAvatar(
                    radius: 22,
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
    await widget.chat.send(widget.thread, text);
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
/// calm surface colour. The tick under my bubbles is earned, never assumed.
class _Bubble extends StatelessWidget {
  const _Bubble({required this.message, required this.theme, required this.i18n});

  final ChatMessage message;
  final ChatThemeOption theme;
  final I18n i18n;

  @override
  Widget build(BuildContext context) {
    final t = i18n.t;
    final mine = message.mine;
    final bubble = Container(
      constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.75),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.only(
          topLeft: const Radius.circular(18),
          topRight: const Radius.circular(18),
          bottomLeft: Radius.circular(mine ? 18 : 5),
          bottomRight: Radius.circular(mine ? 5 : 18),
        ),
        gradient: mine ? LinearGradient(colors: theme.mine) : LinearGradient(colors: theme.theirs),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
        Text(
          message.body,
          style: const TextStyle(fontSize: 14.5, height: 1.35, color: Colors.white),
        ),
        if (mine) ...[
          const SizedBox(height: 3),
          Row(mainAxisSize: MainAxisSize.min, children: [
            Text(_clock(message.at), style: TextStyle(fontSize: 10, color: Colors.white.withValues(alpha: 0.75))),
            const SizedBox(width: 4),
            Icon(
              message.delivered ? (message.nearby ? Icons.bluetooth_connected : Icons.done_all) : Icons.schedule,
              size: 13,
              color: message.delivered ? Colors.white : Colors.white.withValues(alpha: 0.7),
            ),
          ]),
        ],
      ]),
    );
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: message.nearby && !mine
            ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                bubble,
                Padding(
                  padding: const EdgeInsets.only(left: 6, top: 2),
                  child: Text(t('chat.nearby'), style: TextStyle(fontSize: 10, color: Flat.muted(context))),
                ),
              ])
            : bubble,
      ),
    );
  }
}
