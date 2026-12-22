import 'dart:async';
import 'dart:io';
import 'dart:typed_data' show Uint8List;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

/// v99: one hand-drawn stroke on the doodle canvas.
class DoodleStroke {
  const DoodleStroke({required this.color, required this.width, required this.points});

  final Color color;
  final double width;
  final List<Offset> points;
}

/// What DoodleScreen hands back through Navigator.pop.
/// [action] is either 'background' (with [path] saved in app support) or
/// 'send' (PNG bytes only).
class DoodleResult {
  const DoodleResult({required this.action, required this.bytes, this.path});

  final String action;
  final Uint8List bytes;
  final String? path;
}

/// A full-screen drawing pad for WhatsApp-style chat doodles. The PNG can
/// become this conversation's wallpaper or be sent straight as a photo.
class DoodleScreen extends StatefulWidget {
  const DoodleScreen({super.key, this.canvasColor = const Color(0xFF111B21)});

  final Color canvasColor;

  @override
  State<DoodleScreen> createState() => _DoodleScreenState();
}

class _DoodleScreenState extends State<DoodleScreen> {
  static const List<Color> kPalette = <Color>[
    Colors.white,
    Color(0xFF111B21),
    Color(0xFFE53935),
    Color(0xFFFB8C00),
    Color(0xFFFDD835),
    Color(0xFF43A047),
    Color(0xFF1E88E5),
    Color(0xFF8E24AA),
  ];
  static const List<double> kBrushSizes = <double>[3, 7, 14];

  final List<DoodleStroke> _strokes = <DoodleStroke>[];
  final List<List<DoodleStroke>> _undo = <List<DoodleStroke>>[];
  final List<List<DoodleStroke>> _redo = <List<DoodleStroke>>[];
  DoodleStroke? _active;
  Color _color = Colors.white;
  int _brushIndex = 1;
  bool _eraser = false;
  bool _darkCanvas = true;
  bool _busy = false;
  int _revision = 0;
  Size _canvasSize = Size.zero;

  double get _brushWidth => kBrushSizes[_brushIndex];

  void _pushUndo() {
    _undo.add(List<DoodleStroke>.from(_strokes));
    if (_undo.length > 40) _undo.removeAt(0);
    _redo.clear();
  }

  void _onDown(Offset p) {
    if (_busy) return;
    _pushUndo();
    if (_eraser) {
      _eraseAt(p);
      return;
    }
    setState(() {
      _active = DoodleStroke(color: _color, width: _brushWidth, points: <Offset>[p]);
      _revision++;
    });
  }

  void _onMove(Offset p) {
    if (_busy) return;
    if (_eraser) {
      _eraseAt(p);
      return;
    }
    final active = _active;
    if (active == null) return;
    final last = active.points.last;
    if ((p - last).distance < 1.5) return;
    setState(() {
      active.points.add(p);
      _revision++;
    });
  }

  void _onUp() {
    final active = _active;
    if (active == null) return;
    setState(() {
      _strokes.add(active);
      _active = null;
      _revision++;
    });
  }

  /// Erasing removes whole strokes touched by the eraser — no muddy
  /// background-colour patches, and every erase is one clean undo step.
  void _eraseAt(Offset p) {
    final radius = 18.0 + _brushWidth * 0.5;
    final before = _strokes.length;
    _strokes.removeWhere((s) => s.points.any((q) => (q - p).distance <= radius + s.width * 0.5));
    if (_strokes.length != before) {
      setState(() => _revision++);
    }
  }

  void _undoStroke() {
    if (_busy || _undo.isEmpty) return;
    setState(() {
      _redo.add(List<DoodleStroke>.from(_strokes));
      _strokes
        ..clear()
        ..addAll(_undo.removeLast());
      _active = null;
      _revision++;
    });
  }

  void _redoStroke() {
    if (_busy || _redo.isEmpty) return;
    setState(() {
      _undo.add(List<DoodleStroke>.from(_strokes));
      _strokes
        ..clear()
        ..addAll(_redo.removeLast());
      _active = null;
      _revision++;
    });
  }

  void _clear() {
    if (_busy || (_strokes.isEmpty && _active == null)) return;
    _pushUndo();
    setState(() {
      _strokes.clear();
      _active = null;
      _revision++;
    });
  }

  Future<Uint8List> _exportPng(Size size) async {
    final w = size.width.round().clamp(1, 4096);
    final h = size.height.round().clamp(1, 4096);
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    if (_darkCanvas) {
      canvas.drawRect(
        ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
        ui.Paint()..color = widget.canvasColor,
      );
    }
    for (final stroke in _strokes) {
      _paintStroke(canvas, stroke);
    }
    final picture = recorder.endRecording();
    ui.Image? image;
    try {
      image = await picture.toImage(w, h);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) return Uint8List(0);
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } finally {
      image?.dispose();
      picture.dispose();
    }
  }

  Future<void> _finish(String action) async {
    if (_busy || _canvasSize.width <= 0 || _canvasSize.height <= 0) return;
    setState(() => _busy = true);
    try {
      final png = await _exportPng(_canvasSize);
      if (png.isEmpty) {
        if (mounted) setState(() => _busy = false);
        return;
      }
      String? path;
      if (action == 'background') {
        final dir = await getApplicationSupportDirectory();
        final file = File('${dir.path}/sentri-chat-doodle-${DateTime.now().millisecondsSinceEpoch}.png');
        await file.writeAsBytes(png, flush: true);
        path = file.path;
      }
      if (!mounted) return;
      _busy = false;
      Navigator.of(context).pop(DoodleResult(action: action, bytes: png, path: path));
    } catch (_) {
      if (mounted) {
        setState(() => _busy = false);
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not save the drawing')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _darkCanvas ? widget.canvasColor : const Color(0xFF1C2227),
      appBar: AppBar(
        backgroundColor: const Color(0xFF202C33),
        foregroundColor: Colors.white,
        title: const Text('Draw a doodle'),
        actions: [
          IconButton(
            tooltip: 'Undo',
            onPressed: _undo.isEmpty ? null : _undoStroke,
            icon: const Icon(Icons.undo),
          ),
          IconButton(
            tooltip: 'Redo',
            onPressed: _redo.isEmpty ? null : _redoStroke,
            icon: const Icon(Icons.redo),
          ),
          IconButton(
            tooltip: 'Clear',
            onPressed: _clear,
            icon: const Icon(Icons.delete_outline),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Column(children: [
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                _canvasSize = Size(constraints.maxWidth, constraints.maxHeight);
                return Listener(
                  onPointerDown: (e) => _onDown(e.localPosition),
                  onPointerMove: (e) => _onMove(e.localPosition),
                  onPointerUp: (_) => _onUp(),
                  onPointerCancel: (_) => _onUp(),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    child: CustomPaint(
                      size: _canvasSize,
                      painter: _DoodlePainter(
                        strokes: _strokes,
                        active: _active,
                        revision: _revision,
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          Container(
            color: const Color(0xFF202C33),
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Row(children: [
                _ToolButton(
                  icon: Icons.backspace_outlined,
                  label: 'Erase',
                  selected: _eraser,
                  onTap: () => setState(() => _eraser = !_eraser),
                ),
                const SizedBox(width: 8),
                _ToolButton(
                  icon: _darkCanvas ? Icons.dark_mode : Icons.brightness_7,
                  label: _darkCanvas ? 'Dark bg' : 'Clear bg',
                  selected: _darkCanvas,
                  onTap: () => setState(() => _darkCanvas = !_darkCanvas),
                ),
                const Spacer(),
                for (var i = 0; i < kBrushSizes.length; i++)
                  GestureDetector(
                    onTap: () => setState(() => _brushIndex = i),
                    child: Container(
                      width: 38,
                      height: 38,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: _brushIndex == i ? Colors.white.withValues(alpha: 0.14) : null,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: CircleAvatar(
                        radius: kBrushSizes[i] * 0.75,
                        backgroundColor: _eraser ? Colors.white70 : _color,
                      ),
                    ),
                  ),
              ]),
              const SizedBox(height: 10),
              Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                for (final c in kPalette)
                  GestureDetector(
                    onTap: () {
                      setState(() {
                        _color = c;
                        _eraser = false;
                      });
                    },
                    child: Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: c,
                        border: Border.all(
                          color: !_eraser && _color == c ? const Color(0xFF0084FF) : Colors.white24,
                          width: !_eraser && _color == c ? 3 : 1,
                        ),
                      ),
                    ),
                  ),
              ]),
              const SizedBox(height: 12),
              Row(children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _busy ? null : () => unawaited(_finish('background')),
                    icon: const Icon(Icons.wallpaper_outlined, size: 18),
                    label: const Text('Set as wallpaper'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white,
                      side: const BorderSide(color: Colors.white30),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _busy ? null : () => unawaited(_finish('send')),
                    icon: const Icon(Icons.send, size: 17),
                    label: const Text('Send as photo'),
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF0084FF),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                  ),
                ),
              ]),
            ]),
          ),
        ]),
      ),
    );
  }
}

class _ToolButton extends StatelessWidget {
  const _ToolButton({required this.icon, required this.label, required this.selected, required this.onTap});

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFF0084FF).withValues(alpha: 0.25) : null,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, size: 18, color: selected ? const Color(0xFF53BDEB) : Colors.white70),
          const SizedBox(width: 5),
          Text(label, style: TextStyle(fontSize: 12, color: selected ? Colors.white : Colors.white70)),
        ]),
      ),
    );
  }
}

/// One stroke rasteriser shared by the live canvas and the PNG exporter.
void _paintStroke(ui.Canvas canvas, DoodleStroke s) {
  if (s.points.isEmpty) return;
  final paint = ui.Paint()
    ..color = s.color
    ..strokeWidth = s.width
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round
    ..isAntiAlias = true;
  if (s.points.length == 1) {
    canvas.drawCircle(s.points.first, s.width * 0.5, paint..style = PaintingStyle.fill);
    return;
  }
  paint.style = PaintingStyle.stroke;
  final path = ui.Path()..moveTo(s.points.first.dx, s.points.first.dy);
  for (var i = 1; i < s.points.length - 1; i++) {
    final mid = Offset(
      (s.points[i].dx + s.points[i + 1].dx) / 2,
      (s.points[i].dy + s.points[i + 1].dy) / 2,
    );
    path.quadraticBezierTo(s.points[i].dx, s.points[i].dy, mid.dx, mid.dy);
  }
  path.lineTo(s.points.last.dx, s.points.last.dy);
  canvas.drawPath(path, paint);
}

class _DoodlePainter extends CustomPainter {
  _DoodlePainter({required this.strokes, required this.active, required this.revision});

  final List<DoodleStroke> strokes;
  final DoodleStroke? active;
  final int revision;

  @override
  void paint(ui.Canvas canvas, Size size) {
    for (final s in strokes) {
      _paintStroke(canvas, s);
    }
    final a = active;
    if (a != null) _paintStroke(canvas, a);
  }

  @override
  bool shouldRepaint(covariant _DoodlePainter old) =>
      old.revision != revision || old.strokes != strokes || old.active != active;
}
