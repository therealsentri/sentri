import 'package:flutter/material.dart';

import '../../core/i18n/i18n.dart';
import '../../core/settings.dart';
import '../../core/widgets/brand.dart';
import '../../core/widgets/faces3d.dart';
import 'floating3d.dart';

/// Skippable, three-page welcome. The phone mockups are drawn from layered
/// gradients and the app's own 3D faces, so they look like a real device without
/// shipping another image asset.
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

  Future<void> _finish() async {
    await widget.settings.update(introSeen: true);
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
                return Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 28),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      // Tilted phone mockup with a 3D face on its screen.
                      Transform.rotate(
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
                              Icon(p.$3, color: Colors.white, size: 54),
                              const Spacer(),
                              Container(height: 5, width: 70, decoration: BoxDecoration(color: Colors.white70, borderRadius: BorderRadius.circular(8))),
                            ]),
                          ),
                        ),
                      ),
                      const SizedBox(height: 34),
                      Text(p.$1, textAlign: TextAlign.center, style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w800)),
                      const SizedBox(height: 10),
                      Text(p.$2, textAlign: TextAlign.center, style: TextStyle(fontSize: 15, color: cs.onSurface.withValues(alpha: 0.7))),
                      const SizedBox(height: 18),
                      Image.memory(p.$4, width: 46, height: 46, gaplessPlayback: true),
                    ],
                  ),
                );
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
