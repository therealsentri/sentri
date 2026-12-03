import 'dart:async';

import 'package:cryptography_flutter/cryptography_flutter.dart';
import 'package:flutter/material.dart';

import 'app.dart';
import 'core/crash_log.dart';
import 'core/storage/key_value_store.dart';
import 'core/poppins.dart';
import 'features/billing/premium_state.dart';
import 'services.dart';

/// v55: render something on the very first frame. Every slow or failing
/// startup step happens after runApp, so the app can never show a blank screen.
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  FlutterCryptography.enable();
  // The crash notebook goes in FIRST: from here on, every uncaught Flutter or
  // Dart error is written to the phone with a timestamp and stack head, so a
  // crash that "just happens" can be named and fixed even with no cable. The
  // real secure store replaces the in-memory one as soon as _boot has it.
  CrashLog.install(MemoryKeyValueStore());
  runZonedGuarded(() {
    final holder = ValueNotifier<Widget>(const _BootScreen());
    runApp(ValueListenableBuilder<Widget>(
      valueListenable: holder,
      builder: (_, child, __) => child,
    ));
    unawaited(_boot(holder));
  }, (e, st) {
    // Recorded in the notebook (the platform dispatcher never sees zone errors),
    // and the app keeps running: an uncaught async error must not tear down a
    // protection app mid-alert.
    CrashLog.record(e.toString(), st);
  });
}

AppServices? _services;
bool _bootRetried = false;

Future<void> _boot(ValueNotifier<Widget> holder) async {
  try {
    await BrandPoppins.ensure().catchError((_) {});
    // Created exactly once per process: a retry after a partial failure must
    // never build a SECOND set of controllers (double timers, double alerts).
    final services = _services ??= await AppServices.create();
    // Now the real store exists: crashes from here on are recorded properly.
    CrashLog.install(services.store);
    // Restore the cached entitlement first, then check the server in the
    // background. Awaiting the cache prevents it overwriting a fresh answer.
    await PremiumState.bind(services.api, store: services.store);
    unawaited(PremiumState.refresh());
    holder.value = SentriApp(services: services);
  } catch (e, st) {
    debugPrint('startup failed: $e\n$st');
    // A transient failure (storage just waking, a plugin racing first boot) must
    // not land the person on an error screen: record it and try once more
    // quietly. Only a second failure becomes the visible Try-again screen.
    try {
      CrashLog.record('startup failed: $e', st);
    } catch (_) {}
    if (!_bootRetried) {
      _bootRetried = true;
      await Future<void>.delayed(const Duration(milliseconds: 600));
      return _boot(holder);
    }
    holder.value = _BootError(onRetry: () => unawaited(_boot(holder)));
  }
}

class _BootScreen extends StatelessWidget {
  const _BootScreen();
  @override
  Widget build(BuildContext context) => const MaterialApp(
        home: Scaffold(
          body: Center(
            child: CircularProgressIndicator(color: Color(0xFF0E08A3)),
          ),
        ),
      );
}

class _BootError extends StatelessWidget {
  const _BootError({required this.onRetry});
  final VoidCallback onRetry;
  @override
  Widget build(BuildContext context) => MaterialApp(
        home: Scaffold(
          body: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('Sentri could not start', textAlign: TextAlign.center, style: TextStyle(fontSize: 20)),
                  const SizedBox(height: 10),
                  const Text('Your data is safe. Check your connection and try again.', textAlign: TextAlign.center),
                  const SizedBox(height: 18),
                  FilledButton(onPressed: onRetry, child: const Text('Try again')),
                ],
              ),
            ),
          ),
        ),
      );
}
