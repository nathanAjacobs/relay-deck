import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:relay_protocol/relay_protocol.dart';

import '../state/core_controller.dart';

Future<void> showPairingDialog(BuildContext context, CoreController controller) =>
    showDialog<void>(context: context, barrierDismissible: false, builder: (_) => _PairingDialog(controller: controller));

class _PairingDialog extends StatefulWidget {
  const _PairingDialog({required this.controller});
  final CoreController controller;

  @override
  State<_PairingDialog> createState() => _PairingDialogState();
}

class _PairingDialogState extends State<_PairingDialog> {
  PairingInfo? _info;
  String? _error;
  String? _pairedName;
  var _expired = false;
  Timer? _tick;
  StreamSubscription<PairingEvent>? _events;

  @override
  void initState() {
    super.initState();
    _events = widget.controller.pairingEvents.listen((e) {
      setState(() {
        switch (e) {
          case PairingSucceeded(:final deviceName):
            _pairedName = deviceName;
          case PairingEnded():
            if (_pairedName == null) _expired = true;
        }
      });
    });
    _start();
  }

  Future<void> _start() async {
    setState(() {
      _info = null;
      _error = null;
      _expired = false;
    });
    try {
      final info = await widget.controller.startPairing();
      if (!mounted) return;
      setState(() => _info = info);
      _tick?.cancel();
      _tick = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    _events?.cancel();
    if (_pairedName == null && !_expired && _info != null) {
      widget.controller.cancelPairing().catchError((_) {});
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final Widget body;
    if (_pairedName != null) {
      body = Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.check_circle, color: Colors.green, size: 64),
          const SizedBox(height: 12),
          Text('$_pairedName is paired', style: text.titleMedium),
          const SizedBox(height: 4),
          const Text('It will show your deck in a moment.'),
        ],
      );
    } else if (_error != null) {
      body = Text('Could not start pairing: $_error');
    } else if (_expired) {
      body = const Text('The pairing code expired.');
    } else if (_info == null) {
      body = const SizedBox(height: 200, child: Center(child: CircularProgressIndicator()));
    } else {
      final info = _info!;
      final left = Duration(milliseconds: info.expiresAt - DateTime.now().millisecondsSinceEpoch);
      final mmss = left.isNegative
          ? '0:00'
          : '${left.inMinutes}:${(left.inSeconds % 60).toString().padLeft(2, '0')}';
      body = Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text('In the Relay Deck app on your phone, choose "Scan QR code".'),
          const SizedBox(height: 16),
          Container(
            color: Colors.white,
            padding: const EdgeInsets.all(12),
            child: QrImageView(data: info.qrPayload, size: 240),
          ),
          const SizedBox(height: 16),
          const Text('Or choose "Enter code" and type:'),
          const SizedBox(height: 4),
          SelectableText(
            info.code,
            style: text.headlineSmall?.copyWith(fontFamily: 'Consolas', letterSpacing: 2, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 12),
          Text('Expires in $mmss · phone and PC must be on the same network', style: text.bodySmall),
        ],
      );
    }

    return AlertDialog(
      title: const Text('Pair a phone'),
      content: SizedBox(width: 380, child: body),
      actions: [
        if (_expired || _error != null) TextButton(onPressed: _start, child: const Text('New code')),
        FilledButton(
          onPressed: () => Navigator.pop(context),
          child: Text(_pairedName != null ? 'Done' : 'Close'),
        ),
      ],
    );
  }
}
