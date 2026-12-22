import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import '../../core/i18n/i18n.dart';
import '../../core/settings.dart';
import '../../core/widgets/brand.dart';
import '../../core/widgets/faces3d.dart';
import 'floating3d.dart';

/// Skippable, three-page welcome. The phone mockup plays Sentri's own screen
/// recording (`assets/video/intro_preview.mp4`) on a loop inside a real phone
/// frame, so visitors see the actual app instead of a stand-in. If the video
/// cannot be loaded the original gradient mockup is shown instead — never an
/// error state.
class IntroScreen extends StatefulWidget {
  const IntroScreen({super.key, required this.i18n, required this.settings});
  final I18n i18n;
  final AppSettings settings;

  @override
  State<IntroScreen> createState() => _IntroScreenState();
}

class _IntroScreenState extends State<IntroScreen> {
  final _page = PageController();
  int _index = 0;
  VideoPlayerController? _video;
  bool _videoReady = false;

  Future<void> _finish() async {
    await widget.settings.update(introSeen: true);
  }

  @override
  void initState() {
    super.initState();
    _initVideo();
  }

  /// Loads, loops and autoplays the preview recording. Muted: the intro loops
  /// until the user acts, and unexpected audio would be worse than silent.
  Future<void> _initVideo() async {
    final c = VideoPlayerController.asset('assets/video/intro_preview.mp4');
    try {
      await c.initialize();
      await c.setLooping(true);
      await c.setVolume(0);
      if (!mounted) {
        await c.dispose();
        return;
      }
      await c.play();
      if (!mounted) {
        await c.dispose();
        return;
      }
      setState(() {
        _video = c;
        _videoReady = true;
      });
    } catch (_) {
      // Broken/missing asset: fall back to the drawn mockup, never an error.
      try {
        await c.dispose();
      } catch (_) {}
      if (mounted) setState(() => _videoReady = false);
    }
  }

  @override
  void dispose() {
    _page.dispose();
    final v = _video;
    _video = null;
    v?.dispose();
    super.dispose();
  }

  /// The phone: video frame when the recording is ready, otherwise the
  /// original gradient mockup. [maxH] is the vertical budget the page leaves
  /// for the device, so the copy below never overflows on small screens.
  Widget _mockup(int i, IconData icon, double maxH) {
    final v = _video;
    final ready = _videoReady && v != null && v.value.isInitialized && !v.value.hasError;
    if (!ready) {
      // Original drawn phone (also covers the first frames while the video
      // initializes and any failure) — a real-looking device, never a blank.
      return Transform.rotate(
        angle: -0.06,
        child: Container(
          width: 210,
          height: 330,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(32),
            gradient: LinearGradient(colors: [Color(0xFF0E08A3), Color(0xFF4334D6)], begin: Alignment.topLeft, end: Alignment.bottomRight),
            boxShadow: [BoxShadow(color: Colors.black38, blurRadius: 28, offset: const Offset(0, 18))],
          ),
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(children: [
              Image.memory(faces3dAll[(i * 7 + 3) % faces3dAll.length], width: 110, height: 110, gaplessPlayback: true),
              const SizedBox(height: 14),
              Icon(icon, color: Colors.white, size: 54),
              const Spacer(),
              Container(height: 5, width: 70, decoration: BoxDecoration(color: Colors.white70, borderRadius: BorderRadius.circular(8))),
            ]),
          ),
        ),
      );
    }

    // Real phone frame around the looping screen recording.
    var aspect = v!.value.aspectRatio;
    if (aspect <= 0.01 || aspect > 3) aspect = 9 / 19.5;
    var h = maxH;
    var w = h * aspect;
    if (w > 250) {
      w = 250;
      h = w / aspect;
    }
    final size = v.value.size;
    return Transform.rotate(
      angle: -0.06,
      child: Container(
        width: w,
        height: h,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(30),
          color: const Color(0xFF0A0A12),
          boxShadow: [BoxShadow(color: Colors.black38, blurRadius: 28, offset: const Offset(0, 18))],
        ),
        padding: const EdgeInsets.all(7),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(23),
          child: SizedBox.expand(
            child: FittedBox(
              fit: BoxFit.cover,
              child: SizedBox(
                width: size.width > 0 ? size.width : 1080,
                height: size.height > 0 ? size.height : 2400,
                child: VideoPlayer(v),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.i18n.t;
    final cs = Theme.of(context).colorScheme;
    final pages = [
      (t('intro.1.title'), t('intro.1.body'), Icons.sos, f3dsirenBytes),
      (t('intro.2.title'), t('intro.2.body'), Icons.location_on_rounded, f3dshieldBytes),
      (t('intro.3.title'), t('intro.3.body'), Icons.favorite_rounded, f3dsmileBytes),
    ];
    return Scaffold(
      body: SafeArea(
        child: Column(children: [
          Align(
            alignment: Alignment.topRight,
            child: TextButton(
              onPressed: () async {
                await _finish();
                if (context.mounted && Navigator.of(context).canPop()) Navigator.of(context).pop();
              },
              child: Text(t('intro.skip')),
            ),
          ),
          Expanded(
            child: PageView.builder(
              controller: _page,
              itemCount: pages.length,
              onPageChanged: (i) => setState(() => _index = i),
              itemBuilder: (_, i) {
                final p = pages[i];
                return LayoutBuilder(builder: (context, c) {
                  // Vertical budget for the device: keep the copy, dots and
                  // button comfortable even on small screens.
                  var maxH = c.maxHeight * 0.56;
                  if (maxH < 240) maxH = 240;
                  if (maxH > 400) maxH = 400;
                  return Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 28),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        // Tilted phone mockup playing the real app recording.
                        _mockup(i, p.$3, maxH),
                        const SizedBox(height: 34),
                        Text(p.$1, textAlign: TextAlign.center, style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w800)),
                        const SizedBox(height: 10),
                        Text(p.$2, textAlign: TextAlign.center, style: TextStyle(fontSize: 15, color: cs.onSurface.withValues(alpha: 0.7))),
                        const SizedBox(height: 18),
                        Image.memory(p.$4, width: 46, height: 46, gaplessPlayback: true),
                      ],
                    ),
                  );
                });
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(28, 0, 28, 22),
            child: Row(children: [
              PagerDots(index: _index),
              const Spacer(),
              FilledButton(
                onPressed: () async {
                  if (_index < pages.length - 1) {
                    await _page.nextPage(duration: const Duration(milliseconds: 320), curve: Curves.easeOut);
                    return;
                  }
                  await _finish();
                  if (context.mounted && Navigator.of(context).canPop()) Navigator.of(context).pop();
                },
                child: Text(_index < pages.length - 1 ? t('intro.next') : t('intro.start')),
              ),
            ]),
          ),
        ]),
      ),
    );
  }
}
