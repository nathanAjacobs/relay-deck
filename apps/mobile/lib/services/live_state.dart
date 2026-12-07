import 'package:flutter/foundation.dart';

/// Live values from the PC, one listenable per control, so a fader or meter
/// rebuilds on its own updates only (meters change ~20 times a second).
class LiveState {
  /// Whether Voicemeeter is running and this phone is connected.
  final available = ValueNotifier<bool>(false);

  /// Whether the PC is connected to OBS and this phone to the PC.
  final obsAvailable = ValueNotifier<bool>(false);
  final _values = <String, ValueNotifier<Map<String, double>>>{};
  final _levels = <String, ValueNotifier<List<double>?>>{};

  /// A control's values by [VmParam] or [ObsKeys] key: gain in dB, buttons 0
  /// or 1. Empty until the PC reports them; a channel strip has only the
  /// buttons its Voicemeeter edition offers.
  ValueListenable<Map<String, double>> values(String controlId) =>
      _values.putIfAbsent(controlId, () => ValueNotifier(const {}));

  /// Meter levels in dB (left, right); null while unknown.
  ValueListenable<List<double>?> level(String controlId) =>
      _levels.putIfAbsent(controlId, () => ValueNotifier(null));

  void applyState(bool isAvailable, bool isObsAvailable, Map<String, Map<String, double>> values) {
    available.value = isAvailable;
    obsAvailable.value = isObsAvailable;
    for (final e in values.entries) {
      final notifier = this.values(e.key) as ValueNotifier<Map<String, double>>;
      notifier.value = Map.unmodifiable({...notifier.value, ...e.value});
    }
    if (!isAvailable) _clearLevels();
  }

  /// These controls changed on the PC: drop their values until it reports new ones.
  void forget(Iterable<String> controlIds) {
    for (final id in controlIds) {
      _values[id]?.value = const {};
      _levels[id]?.value = null;
    }
  }

  void applyLevels(Map<String, List<double>> levels) {
    for (final e in levels.entries) {
      (level(e.key) as ValueNotifier<List<double>?>).value = e.value;
    }
  }

  /// The connection dropped: keep the last values on screen, but disabled.
  void disconnected() {
    available.value = false;
    obsAvailable.value = false;
    _clearLevels();
  }

  void _clearLevels() {
    for (final l in _levels.values) {
      l.value = null;
    }
  }

  /// A different PC (or none): forget everything.
  void reset() {
    disconnected();
    for (final v in _values.values) {
      v.value = const {};
    }
  }
}
