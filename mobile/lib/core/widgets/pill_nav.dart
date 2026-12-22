import 'package:flutter/material.dart';

import '../theme.dart';
import 'flat.dart';

/// The floating flat pill tab bar shared by the main Sentri shell and the
/// leaderboard's lower bar: one solid rounded panel, the chosen tab filled with
/// the mode's ink chip (near-black on light, white on dark). No translucency,
/// no blur, no heavy NavigationBar block.
class SentriPillNav extends StatelessWidget {
  const SentriPillNav({super.key, required this.labels, required this.icons, required this.selected, required this.index, required this.onTap});
  final List<String> labels;
  final List<IconData> icons;
  final List<IconData> selected;
  final int index;
  final ValueChanged<int> onTap;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final bar = dark ? const Color(0xFF17181D) : Colors.white;
    final chip = dark ? Colors.white : SentriColors.inkDark;
    final chipInk = dark ? SentriColors.inkDark : Colors.white;
    final idle = Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.62);
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 4, 18, 10),
        child: Container(
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: bar,
            borderRadius: BorderRadius.circular(999),
            boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: dark ? 0.4 : 0.08), blurRadius: 16, offset: const Offset(0, 6))],
          ),
          child: Row(
            children: [
              for (var i = 0; i < labels.length; i++)
                Expanded(
                  child: TapBounce(
                    onTap: () => onTap(i),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 180),
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      decoration: BoxDecoration(
                        color: i == index ? chip : Colors.transparent,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        Icon(i == index ? selected[i] : icons[i], size: 21, color: i == index ? chipInk : idle),
                        const SizedBox(height: 2),
                        Text(labels[i], maxLines: 1, overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 10.5, fontWeight: i == index ? FontWeight.w700 : FontWeight.w500, color: i == index ? chipInk : idle)),
                      ]),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
