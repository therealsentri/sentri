import 'package:flutter/material.dart';

/// v85: chat themes, the way Messenger lets a conversation wear a colour.
/// A theme recolours the bubbles, the header and the send button of ONE
/// conversation; the choice is stored on the phone per thread.
class ChatThemeOption {
  const ChatThemeOption({
    required this.id,
    required this.mine,
    required this.theirs,
    required this.accent,
    this.labelKey,
  });

  /// Stable id stored in settings ('classic', 'sunset', ...).
  final String id;

  /// My bubbles' gradient (top → bottom).
  final List<Color> mine;

  /// Their bubbles' gradient.
  final List<Color> theirs;

  /// The conversation's accent (app bar tint, send button, selected ring).
  final Color accent;

  @override
  bool operator ==(Object other) => other is ChatThemeOption && other.id == id;
  @override
  int get hashCode => id.hashCode;
}

/// The shipped themes. Messenger-inspired but Sentri's own: the first one is
/// the app's indigo, the rest are calm colours that read well on dark and light.
const List<ChatThemeOption> kChatThemes = [
  ChatThemeOption(id: 'classic', mine: [Color(0xFF6C5CE7), Color(0xFF5348C8)], theirs: [Color(0xFF2A2A3C), Color(0xFF232332)], accent: Color(0xFF5348C8)),
  ChatThemeOption(id: 'sunset', mine: [Color(0xFFFF7BAC), Color(0xFFD6336C)], theirs: [Color(0xFF2A2A3C), Color(0xFF232332)], accent: Color(0xFFD6336C)),
  ChatThemeOption(id: 'ocean', mine: [Color(0xFF38B6FF), Color(0xFF0277BD)], theirs: [Color(0xFF2A2A3C), Color(0xFF232332)], accent: Color(0xFF0277BD)),
  ChatThemeOption(id: 'forest', mine: [Color(0xFF2ECC71), Color(0xFF1E8A4C)], theirs: [Color(0xFF2A2A3C), Color(0xFF232332)], accent: Color(0xFF1E8A4C)),
  ChatThemeOption(id: 'mango', mine: [Color(0xFFFFB347), Color(0xFFFF8C00)], theirs: [Color(0xFF2A2A3C), Color(0xFF232332)], accent: Color(0xFFFF8C00)),
  ChatThemeOption(id: 'lilac', mine: [Color(0xFFB39DDB), Color(0xFF7E57C2)], theirs: [Color(0xFF2A2A3C), Color(0xFF232332)], accent: Color(0xFF7E57C2)),
  ChatThemeOption(id: 'mint', mine: [Color(0xFF4ECDC4), Color(0xFF1AA39A)], theirs: [Color(0xFF2A2A3C), Color(0xFF232332)], accent: Color(0xFF1AA39A)),
  ChatThemeOption(id: 'night', mine: [Color(0xFF4A4A6A), Color(0xFF2C2C45)], theirs: [Color(0xFF2A2A3C), Color(0xFF232332)], accent: Color(0xFF4A4A6A)),
];

ChatThemeOption chatThemeById(String? id) =>
    kChatThemes.firstWhere((t) => t.id == id, orElse: () => kChatThemes.first);
