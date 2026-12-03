import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/net/api.dart';
import '../../core/widgets/brand.dart';
import 'premium_state.dart';

/// v51: the only place in the app where a purchase starts. The decision about
/// what is unlocked lives on the server (users.plan), never here.
class UpgradeScreen extends StatefulWidget {
  const UpgradeScreen({super.key, required this.api});
  final SentriApi api;

  @override
  State<UpgradeScreen> createState() => _UpgradeScreenState();
}

class _UpgradeScreenState extends State<UpgradeScreen> with WidgetsBindingObserver {
  String _rail = 'paystack';
  String _plan = 'monthly';
  String? _current;
  String? _error;
  bool _busy = false;
  final TextEditingController _email = TextEditingController();
  final TextEditingController _memberPhone = TextEditingController();
  List<Map<String, dynamic>> _members = const [];
  Map<String, dynamic>? _config;
  bool _triedFallbackRail = false;

  bool get _railReady => _config?[_rail] != false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    PremiumState.refresh();
    widget.api.billingConfig().then((c) {
      if (mounted) setState(() => _config = c);
    }).catchError((_) {});
    widget.api.billingStatus().then((s) {
      if (!mounted) return;
      final plan = s['plan'] as String? ?? 'free';
      setState(() => _current = plan);
      if (plan == 'family') unawaited(_loadFamily());
    }).catchError((_) {});
  }

  Future<void> _loadFamily() async {
    try {
      final members = await widget.api.familyMembers();
      if (mounted) setState(() => _members = members);
    } catch (_) {}
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      PremiumState.refresh(force: true);
      widget.api.billingStatus().then((s) {
        if (mounted) setState(() => _current = s['plan'] as String? ?? 'free');
      }).catchError((_) {});
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _email.dispose();
    _memberPhone.dispose();
    super.dispose();
  }

  static const _plans = [
    ('monthly', 'Monthly', '₦1,200 / \$2.99', 'Everything premium, billed monthly.'),
    ('yearly', 'Yearly', '₦12,000', 'Two months free. One payment for the year.'),
    ('family', 'Family', '₦20,000 / year', 'Up to five people in one household.'),
  ];

  Future<void> _pay() async {
    // A rail the server does not offer yet falls through to the one that is,
    // silently: the person asked to pay, not to read an apology.
    if (!_railReady) _rail = _rail == 'paystack' ? 'creem' : 'paystack';
    final email = _email.text.trim();
    if (!email.contains('@') || !email.contains('.')) {
      setState(() => _error = 'Enter your email so the payment receipt reaches you.');
      return;
    }
    setState(() { _busy = true; _error = null; });
    try {
      final url = await widget.api.billingCheckout(_rail, _plan, email: email);
      if (url.isEmpty) throw const FormatException('No checkout URL returned');
      final uri = Uri.parse(url);
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok && mounted) setState(() => _error = 'Could not open the payment page.');
    } on ApiHttpError catch (e) {
      if (!mounted) return;
      if (e.code == 'payments_not_configured') {
        // The chosen rail is not offered by the server (yet): pay through the
        // other one instead of showing a setup notice. One retry, no message.
        if (!_triedFallbackRail) {
          _triedFallbackRail = true;
          setState(() {
            _rail = _rail == 'paystack' ? 'creem' : 'paystack';
            _busy = false;
          });
          return _pay();
        }
        setState(() { _busy = false; _triedFallbackRail = false; });
        return;
      }
      setState(() => _error = switch (e.code) {
        'checkout_failed' => 'The payment provider did not respond. Try again in a moment.',
        'rate_limited' => 'Too many attempts. Wait a moment and try again.',
        _ => 'Payment could not start (${e.status}). Try again in a moment.',
      });
    } on ApiUnreachable catch (_) {
      if (mounted) setState(() => _error = 'No connection right now. Check your data and try again.');
    } catch (_) {
      if (mounted) setState(() => _error = 'The payment page could not be opened. Check your browser and try again.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Sentri Premium')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(18, 12, 18, 28),
        children: [
          // Playful 3D card — replaces the flat oval.
          SizedBox(
            height: 188,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Positioned(
                  top: 8,
                  child: Container(
                    width: 250, height: 150,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(24),
                      gradient: const LinearGradient(colors: [Color(0xFF0E08A3), Color(0xFF4B2FE8)]),
                      boxShadow: [BoxShadow(color: const Color(0xFF0E08A3).withValues(alpha: .35), blurRadius: 28, offset: const Offset(0, 18))],
                    ),
                  ),
                ),
                Positioned(
                  top: 20,
                  child: Transform.rotate(
                    angle: -0.11,
                    child: Container(
                      width: 250, height: 150,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(24),
                        gradient: const LinearGradient(
                          begin: Alignment.topLeft, end: Alignment.bottomRight,
                          colors: [Color(0xFF17205C), Color(0xFF0E08A3), Color(0xFF6C4BFF)],
                        ),
                        border: Border.all(color: Colors.white.withValues(alpha: .22)),
                        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: .28), blurRadius: 22, offset: const Offset(0, 14))],
                      ),
                      child: Stack(
                        children: [
                          Positioned(right: 18, top: 18, child: Icon(Icons.wifi, color: Colors.white.withValues(alpha: .85), size: 22)),
                          const Positioned(left: 22, top: 28, child: SentriMark(size: 26, color: Colors.white)),
                          Positioned(left: 22, bottom: 44, child: Text('SENTRI', style: TextStyle(color: Colors.white.withValues(alpha: .85), fontSize: 13, letterSpacing: 3))),
                          const Positioned(left: 22, bottom: 16, child: Text('••••  ••••  ••••  2026', style: TextStyle(color: Colors.white, fontSize: 15, letterSpacing: 2))),
                          const Positioned(right: 20, bottom: 14, child: Row(children: [
                            CircleAvatar(radius: 13, backgroundColor: Color(0xFFEB001B)),
                            CircleAvatar(radius: 13, backgroundColor: Color(0xFFF79E1B)),
                          ])),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Text('Safety stays free.', style: Theme.of(context).textTheme.headlineSmall),
          const SizedBox(height: 6),
          const Text('Travel, gyms, health suite, exercise, water reminders, find my phone, history and more. Your emergency alarm is always free.'),
          if (_current != null && _current != 'free') ...[
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(14),
                gradient: const LinearGradient(colors: [Color(0xFFEDEBFF), Color(0xFFDDF7E6)]),
              ),
              child: Text('Current plan: $_current', style: const TextStyle(color: Color(0xFF0E08A3))),
            ),
          ],
          const SizedBox(height: 18),
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'paystack', label: Text('Nigeria · Paystack')),
              ButtonSegment(value: 'creem', label: Text('International · Card')),
            ],
            selected: {_rail},
            onSelectionChanged: (v) { if (v.isNotEmpty) setState(() => _rail = v.first); },
          ),
          const SizedBox(height: 16),
          for (final p in _plans)
            Container(
              margin: const EdgeInsets.only(bottom: 10),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(18),
                gradient: p.$1 == _plan
                    ? const LinearGradient(colors: [Color(0xFFEDEBFF), Color(0xFFE8F8EE)])
                    : const LinearGradient(colors: [Color(0xFFF7F7FB), Color(0xFFF0F2F8)]),
                border: Border.all(color: p.$1 == _plan ? const Color(0xFF0E08A3) : Colors.transparent, width: 1.5),
              ),
              child: RadioListTile<String>(
                value: p.$1,
                groupValue: _plan,
                onChanged: (v) => setState(() => _plan = v ?? 'monthly'),
                title: Text(p.$2, style: const TextStyle(fontWeight: FontWeight.w600)),
                subtitle: Text('${p.$3} · ${p.$4}'),
              ),
            ),
          if (_current == 'family') ...[
            const SizedBox(height: 14),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Text('Your family (4 seats)', style: TextStyle(fontWeight: FontWeight.w700)),
                  const SizedBox(height: 6),
                  const Text('Add the people you paid for by their phone number. They get Premium until your plan ends.', style: TextStyle(fontSize: 12.5)),
                  const SizedBox(height: 10),
                  ..._members.map((m) => ListTile(
                        dense: true,
                        leading: const Icon(Icons.person_outline),
                        title: Text('Member ${m['userId'].toString().substring(0, 8)}'),
                        trailing: IconButton(
                          icon: const Icon(Icons.person_remove_outlined),
                          onPressed: () async {
                            await widget.api.familyRemove(m['userId'].toString());
                            await _loadFamily();
                          },
                        ),
                      )),
                  TextField(controller: _memberPhone, keyboardType: TextInputType.phone, decoration: const InputDecoration(labelText: 'Member phone number')),
                  const SizedBox(height: 8),
                  FilledButton.tonal(
                    onPressed: () async {
                      final p = _memberPhone.text.trim();
                      if (p.isEmpty) return;
                      try {
                        await widget.api.familyAdd(p);
                        _memberPhone.clear();
                        await _loadFamily();
                      } catch (_) {}
                    },
                    child: const Text('Add member'),
                  ),
                ]),
              ),
            ),
          ],
          const SizedBox(height: 12),
          TextField(
            controller: _email,
            keyboardType: TextInputType.emailAddress,
            autocorrect: false,
            decoration: const InputDecoration(labelText: 'Email for your receipt', hintText: 'you@example.com', prefixIcon: Icon(Icons.email_outlined)),
          ),
          if (_error != null) ...[
            const SizedBox(height: 10),
            Text(_error!, style: TextStyle(color: cs.error)),
          ],
          const SizedBox(height: 10),
          FilledButton(
            onPressed: _busy ? null : _pay,
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16))),
            child: Text(_busy ? 'Opening payment page…' : 'Continue to secure payment'),
          ),
          const SizedBox(height: 10),
          const Text('Payments are processed by Paystack (Nigeria) or Creem (international). Sentri never sees your card details.', textAlign: TextAlign.center),
        ],
      ),
    );
  }
}
