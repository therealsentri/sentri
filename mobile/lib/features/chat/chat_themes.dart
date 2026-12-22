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
    this.flat = false,
  });

  /// Stable id stored in settings ('classic', 'sunset', ...).
  final String id;

  /// My bubbles' gradient (top → bottom). When [flat] is true, only the
  /// first colour is used — the WhatsApp dark flat look.
  final List<Color> mine;

  /// Their bubbles' gradient.
  final List<Color> theirs;

  /// The conversation's accent (send button, selected ring, voice meter).
  final Color accent;

  /// True for the default flat WhatsApp-style conversation.
  final bool flat;

  @override
  bool operator ==(Object other) => other is ChatThemeOption && other.id == id;
  @override
  int get hashCode => id.hashCode;
}

/// The shipped themes. The default is the flat dark WhatsApp palette; the
/// other seven are Messenger-style gradients that still work per thread.
const List<ChatThemeOption> kChatThemes = [
  ChatThemeOption(id: 'classic', mine: [Color(0xFF005C4B)], theirs: [Color(0xFF202C33)], accent: Color(0xFF0084FF), flat: true),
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

/// v99: the conversation WALLPAPER, independent of the bubble theme.
///
/// `type` is one of:
///  * `'pattern'` — dark solid colour (no image, no doodles);
///  * `'doodle'`  — the faint built-in doodle pattern, OR a hand-drawn doodle
///    PNG saved under [imagePath];
///  * `'image'`   — a photo picked from the gallery, saved under [imagePath].
///
/// [color] is the base canvas behind the image/pattern, [dim] is the black
/// scrim opacity (0 = none), and [tiled] repeats an image instead of centring
/// it with BoxFit.cover. Persisted as JSON per thread in `chat.backgrounds.v1`.
class ChatBackground {
  const ChatBackground({
    required this.type,
    required this.color,
    this.imagePath,
    this.dim = 0.0,
    this.tiled = false,
  });

  final String type;
  final Color color;
  final String? imagePath;
  final double dim;
  final bool tiled;

  ChatBackground copyWith({String? type, Color? color, String? imagePath, double? dim, bool? tiled}) => ChatBackground(
        type: type ?? this.type,
        color: color ?? this.color,
        imagePath: imagePath ?? this.imagePath,
        dim: dim ?? this.dim,
        tiled: tiled ?? this.tiled,
      );

  Map<String, dynamic> toJson() => {
        'type': type,
        'color': color.value,
        if (imagePath != null) 'imagePath': imagePath,
        'dim': dim,
        'tiled': tiled,
      };

  factory ChatBackground.fromJson(Map<String, dynamic> j) {
    final type = j['type'] is String ? j['type'] as String : 'pattern';
    final color = Color((j['color'] as num?)?.toInt() ?? kChatBackgrounds.first.color.value);
    final path = j['imagePath'] is String ? j['imagePath'] as String : null;
    final dim = ((j['dim'] as num?)?.toDouble() ?? 0.0).clamp(0.0, 0.85).toDouble();
    final tiled = j['tiled'] == true;
    return ChatBackground(type: type, color: color, imagePath: path, dim: dim, tiled: tiled);
  }

  @override
  bool operator ==(Object other) =>
      other is ChatBackground &&
      other.type == type &&
      other.color == color &&
      other.imagePath == imagePath &&
      other.dim == dim &&
      other.tiled == tiled;

  @override
  int get hashCode => Object.hash(type, color, imagePath, dim, tiled);
}

/// Dark WhatsApp-style wallpapers plus the faint doodle pattern option.
const List<ChatBackground> kChatBackgrounds = [
  ChatBackground(type: 'doodle', color: Color(0xFF111B21)), // faint doodle pattern (default)
  ChatBackground(type: 'pattern', color: Color(0xFF111B21)), // #111B21
  ChatBackground(type: 'pattern', color: Color(0xFF0B141A)), // #0B141A
  ChatBackground(type: 'pattern', color: Color(0xFF1F2C34)), // #1F2C34
  ChatBackground(type: 'pattern', color: Color(0xFF2A2C36)), // #2A2C36
  ChatBackground(type: 'pattern', color: Color(0xFF102A26)), // #102A26
];

ChatBackground get kDefaultChatBackground => kChatBackgrounds.first;
