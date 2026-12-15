import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:relay_protocol/relay_protocol.dart';

import '../services/deck_client.dart';

const _radius = 14.0;

/// One placed control, wired to the [DeckClient] in the tree.
class ControlTile extends StatelessWidget {
  const ControlTile({super.key, required this.control, this.interactive = true});
  final DeckControl control;

  /// False in edit mode: drawn normally but ignores touches.
  final bool interactive;

  @override
  Widget build(BuildContext context) {
    final client = context.read<DeckClient>();
    final online = context.select<DeckClient, bool>((c) => c.status == DeckStatus.online);
    final enabled = online || !interactive;
    final live = client.live;
    final tile = switch (control.kind) {
      ButtonKind() => ButtonTile(control: control, enabled: enabled, onPress: () => client.press(control)),
      MacroKind() => ButtonTile(
        control: control,
        enabled: enabled,
        onPress: () => client.press(control),
        values: live.values(control.id),
      ),
      VmMuteKind() => MuteTile(
        control: control,
        values: live.values(control.id),
        available: live.available,
        enabled: enabled,
        onPress: () => client.press(control),
      ),
      VmGainKind() => FaderTile(
        control: control,
        values: live.values(control.id),
        available: live.available,
        level: control.hasMeter ? live.level(control.id) : null,
        enabled: enabled,
        onChanged: (v) => client.setValue(control.id, v),
        onToggle: (key) => client.press(control, param: key),
      ),
      VmMeterKind() => MeterTile(control: control, level: live.level(control.id), available: live.available),
      ObsKind() => MuteTile(
        control: control,
        values: live.values(control.id),
        available: live.obsAvailable,
        enabled: enabled,
        onPress: () => client.press(control),
        look: switch (control.kind) {
          ObsSceneKind() => const ToggleLook(ObsKeys.active, Icons.videocam, Icons.videocam_outlined, 'On program', 'Off'),
          ObsRecordKind() => const ToggleLook(ObsKeys.active, Icons.stop, Icons.fiber_manual_record, 'Recording', 'Not recording'),
          ObsStreamKind() => const ToggleLook(ObsKeys.active, Icons.sensors, Icons.sensors_off, 'Live', 'Not live'),
          ObsVisibilityKind() => const ToggleLook(ObsKeys.visible, Icons.visibility, Icons.visibility_off, 'Shown', 'Hidden'),
          _ => const ToggleLook(ObsKeys.mute, Icons.mic_off, Icons.mic, 'Muted', 'On'),
        },
      ),
    };
    return interactive ? tile : IgnorePointer(child: tile);
  }
}

Color _onColor(Color c) => c.computeLuminance() > 0.5 ? Colors.black87 : Colors.white;

/// A folder: its name over a folder icon. Tapping it opens its pages.
class FolderTile extends StatelessWidget {
  const FolderTile({super.key, required this.folder, this.onOpen});
  final DeckFolder folder;

  /// Null in edit mode, where the editor takes the taps.
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final base = Color(folder.argb);
    final on = _onColor(base);
    final tile = DecoratedBox(
      decoration: BoxDecoration(
        color: base,
        borderRadius: BorderRadius.circular(_radius),
        boxShadow: const [BoxShadow(blurRadius: 6, offset: Offset(0, 3), color: Colors.black38)],
      ),
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Flexible(child: FittedBox(child: Icon(Icons.folder_open, color: on.withValues(alpha: 0.85), size: 28))),
            Text(
              folder.name,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: on, fontWeight: FontWeight.w600, fontSize: 15),
            ),
          ],
        ),
      ),
    );
    if (onOpen == null) return tile;
    return Semantics(
      button: true,
      label: 'Open folder ${folder.name}',
      excludeSemantics: true,
      child: GestureDetector(
        onTap: () {
          HapticFeedback.selectionClick();
          onOpen!();
        },
        child: tile,
      ),
    );
  }
}

void _showError(BuildContext context, Object e) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text('$e'), duration: const Duration(seconds: 2)));
}

/// A button that runs its action on the PC when tapped. A macro's button
/// also shows, from [values], while it runs.
class ButtonTile extends StatefulWidget {
  const ButtonTile({super.key, required this.control, required this.enabled, required this.onPress, this.values});
  final DeckControl control;
  final bool enabled;
  final Future<void> Function() onPress;
  final ValueListenable<Map<String, double>>? values;

  @override
  State<ButtonTile> createState() => _ButtonTileState();
}

class _ButtonTileState extends State<ButtonTile> {
  var _down = false;
  var _failed = false;

  Future<void> _tap() async {
    HapticFeedback.lightImpact();
    try {
      await widget.onPress();
    } catch (e) {
      if (!mounted) return;
      HapticFeedback.heavyImpact();
      setState(() => _failed = true);
      _showError(context, e);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      if (mounted) setState(() => _failed = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.control;
    final base = Color(c.argb);
    final color = _failed ? Colors.red.shade900 : base;
    return Opacity(
      opacity: widget.enabled ? 1 : 0.4,
      child: GestureDetector(
        onTapDown: widget.enabled ? (_) => setState(() => _down = true) : null,
        onTapCancel: () => setState(() => _down = false),
        onTapUp: widget.enabled
            ? (_) {
                setState(() => _down = false);
                _tap();
              }
            : null,
        child: AnimatedScale(
          scale: _down ? 0.92 : 1,
          duration: const Duration(milliseconds: 80),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 150),
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(_radius),
              boxShadow: _down ? null : const [BoxShadow(blurRadius: 6, offset: Offset(0, 3), color: Colors.black38)],
            ),
            padding: const EdgeInsets.all(6),
            alignment: Alignment.center,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Text(
                  c.label,
                  textAlign: TextAlign.center,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: _onColor(base), fontWeight: FontWeight.w600, fontSize: 15),
                ),
                if (widget.values case final values?)
                  Positioned(
                    top: 0,
                    right: 0,
                    child: ValueListenableBuilder(
                      valueListenable: values,
                      builder: (context, v, _) => (v[MacroKeys.running] ?? 0) >= 0.5
                          ? SizedBox.square(
                              dimension: 14,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: _onColor(base),
                                semanticsLabel: 'Running',
                              ),
                            )
                          : const SizedBox.shrink(),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// How a [MuteTile] shows a value: which key it reads, and its icons and
/// spoken labels when the value is on (1) and off (0).
class ToggleLook {
  const ToggleLook(this.key, this.onIcon, this.offIcon, this.onLabel, this.offLabel);
  final String key;
  final IconData onIcon;
  final IconData offIcon;
  final String onLabel;
  final String offLabel;

  static const mute = ToggleLook(VmParam.mute, Icons.volume_off, Icons.volume_up, 'Muted', 'On');
}

/// A toggle that shows the live state: a Voicemeeter mute, or an OBS scene,
/// record, stream or mute control. It fills with the control's color while on.
class MuteTile extends StatefulWidget {
  const MuteTile({
    super.key,
    required this.control,
    required this.values,
    required this.available,
    required this.enabled,
    required this.onPress,
    this.look = ToggleLook.mute,
  });
  final ToggleLook look;
  final DeckControl control;
  final ValueListenable<Map<String, double>> values;
  final ValueListenable<bool> available;
  final bool enabled;
  final Future<void> Function() onPress;

  @override
  State<MuteTile> createState() => _MuteTileState();
}

class _MuteTileState extends State<MuteTile> {
  var _busy = false;

  Future<void> _tap() async {
    HapticFeedback.lightImpact();
    setState(() => _busy = true);
    try {
      await widget.onPress();
    } catch (e) {
      if (mounted) _showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = Color(widget.control.argb);
    return ListenableBuilder(
      listenable: Listenable.merge([widget.values, widget.available]),
      builder: (context, _) {
        final look = widget.look;
        final mute = widget.values.value[look.key];
        final muted = (mute ?? 0) >= 0.5;
        final usable = widget.enabled && widget.available.value && mute != null;
        final fg = muted ? _onColor(color) : scheme.onSurface;
        return Opacity(
          opacity: usable ? 1 : 0.4,
          child: Material(
            color: muted ? color : scheme.surfaceContainerHigh,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(_radius),
              side: BorderSide(color: color, width: 2),
            ),
            child: InkWell(
              borderRadius: BorderRadius.circular(_radius),
              onTap: usable && !_busy ? _tap : null,
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      muted ? look.onIcon : look.offIcon,
                      color: fg,
                      semanticLabel: muted ? look.onLabel : look.offLabel,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      widget.control.label,
                      textAlign: TextAlign.center,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: fg, fontWeight: FontWeight.w600, fontSize: 13),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Maps dB to 0..1 along a fader or meter.
double dbFraction(double db) => ((db - gainMinDb) / (gainMaxDb - gainMinDb)).clamp(0.0, 1.0);

String formatDb(double db) => '${db > 0 ? '+' : ''}${db.toStringAsFixed(1)} dB';

/// The gain as Voicemeeter writes it on a fader handle: `0dB`, `-6.0`, `+3.5`.
String handleDb(double db) => db == 0 ? '0dB' : '${db > 0 ? '+' : ''}${db.toStringAsFixed(1)}';

/// A Voicemeeter channel strip: the gain fader, with the strip's level meter
/// and its buttons (routing to buses A1.. and B1.., mono, solo, mute) as the
/// PC reports them, so it shows what the running edition has.
///
/// Dragging the fader moves it relative to where the finger started, so
/// touching it does not make it jump. Double-tap resets to 0 dB. While the
/// finger is down, and briefly after, gain updates from the PC are ignored so
/// the fader does not jitter under the finger as its own changes echo back.
///
/// Too small for the button panel, it keeps only the mute button.
class FaderTile extends StatefulWidget {
  const FaderTile({
    super.key,
    required this.control,
    required this.values,
    required this.available,
    this.level,
    required this.enabled,
    required this.onChanged,
    required this.onToggle,
  });
  final DeckControl control;

  /// By [VmParam] key.
  final ValueListenable<Map<String, double>> values;
  final ValueListenable<bool> available;
  final ValueListenable<List<double>?>? level;
  final bool enabled;
  final ValueChanged<double> onChanged;

  /// Taps a strip button by its [VmParam] key.
  final Future<void> Function(String key) onToggle;

  /// How long PC updates stay ignored after the finger lifts.
  static const echoHold = Duration(milliseconds: 600);

  /// Narrower than this (logical pixels), a vertical strip shows only the mute button.
  static const panelMinWidth = 120.0;

  /// The strip's buttons in Voicemeeter's order: routing, then mono, solo, mute.
  static List<String> buttons(Map<String, double> values) => [
    ...VmParam.routes(values.keys),
    for (final k in const [VmParam.mono, VmParam.solo, VmParam.mute])
      if (values.containsKey(k)) k,
  ];

  @override
  State<FaderTile> createState() => _FaderTileState();
}

class _FaderTileState extends State<FaderTile> {
  double? _local;
  var _dragging = false;
  Timer? _hold;

  bool get _holding => _dragging || (_hold?.isActive ?? false);

  @override
  void dispose() {
    _hold?.cancel();
    super.dispose();
  }

  void _start(double current) {
    _hold?.cancel();
    setState(() {
      _dragging = true;
      _local = current;
    });
  }

  void _move(double deltaFraction) {
    final before = _local!;
    final next = (before + deltaFraction * (gainMaxDb - gainMinDb)).clamp(gainMinDb, gainMaxDb);
    if ((before < 0) != (next < 0) || next == gainMinDb || next == gainMaxDb) {
      if (next != before) HapticFeedback.selectionClick();
    }
    setState(() => _local = next);
    widget.onChanged((next * 10).roundToDouble() / 10);
  }

  void _end() {
    setState(() => _dragging = false);
    _hold = Timer(FaderTile.echoHold, () {
      if (mounted) setState(() {});
    });
  }

  void _reset() {
    HapticFeedback.mediumImpact();
    _hold?.cancel();
    setState(() => _local = 0);
    widget.onChanged(0);
    _end();
  }

  Future<void> _toggle(String key) async {
    HapticFeedback.lightImpact();
    try {
      await widget.onToggle(key);
    } catch (e) {
      if (mounted) _showError(context, e);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = Color(widget.control.argb);
    return ListenableBuilder(
      listenable: Listenable.merge([widget.values, widget.available]),
      builder: (context, _) {
        final values = widget.values.value;
        final live = values[VmParam.gain];
        final shown = _holding ? _local : live;
        final usable = widget.enabled && widget.available.value && live != null;
        final buttons = FaderTile.buttons(values);
        return LayoutBuilder(
          builder: (context, box) {
            final vertical = box.maxHeight >= box.maxWidth;
            final panel = vertical ? box.maxWidth >= FaderTile.panelMinWidth : box.maxHeight >= 110;
            final shownButtons = panel ? buttons : [if (values.containsKey(VmParam.mute)) VmParam.mute];
            Widget track(double length) => Semantics(
              key: const ValueKey('fader-track'),
              slider: true,
              label: widget.control.label,
              value: shown == null ? '' : formatDb(shown),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onDoubleTap: usable ? _reset : null,
                onVerticalDragStart: usable && vertical ? (_) => _start(shown ?? 0) : null,
                onVerticalDragUpdate: usable && vertical ? (d) => _move(-d.delta.dy / length) : null,
                onVerticalDragEnd: usable && vertical ? (_) => _end() : null,
                onHorizontalDragStart: usable && !vertical ? (_) => _start(shown ?? 0) : null,
                onHorizontalDragUpdate: usable && !vertical ? (d) => _move(d.delta.dx / length) : null,
                onHorizontalDragEnd: usable && !vertical ? (_) => _end() : null,
                child: LayoutBuilder(
                  builder: (context, size) {
                    final f = shown == null ? null : dbFraction(shown);
                    return Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Positioned.fill(
                          child: CustomPaint(
                            painter: _FaderPainter(
                              fraction: f,
                              zero: dbFraction(0),
                              color: color,
                              track: scheme.surfaceContainerHighest,
                              tick: scheme.outline,
                              vertical: vertical,
                            ),
                          ),
                        ),
                        if (f != null)
                          Positioned.fromRect(
                            rect: FaderHandle.rect(size.biggest, f, vertical: vertical),
                            child: FaderHandle(text: handleDb(shown!), color: color),
                          ),
                      ],
                    );
                  },
                ),
              ),
            );
            Widget strip(Axis direction) => StripButtons(
              keys: shownButtons,
              values: values,
              color: color,
              direction: direction,
              onTap: usable ? _toggle : null,
            );
            final meter = widget.level == null
                ? null
                : LevelBars(level: widget.level!, vertical: vertical, thickness: vertical ? 6 : 5);
            final label = Text(
              widget.control.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
            );
            final hasButtons = shownButtons.isNotEmpty;
            return Opacity(
              opacity: usable ? 1 : 0.4,
              child: Container(
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(_radius),
                ),
                padding: const EdgeInsets.all(8),
                child: vertical
                    ? Column(
                        children: [
                          label,
                          const SizedBox(height: 6),
                          // Meter, fader and buttons with even space around each.
                          Expanded(
                            child: LayoutBuilder(
                              builder: (context, b) => Row(
                                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  ?meter,
                                  SizedBox(width: 44, child: track(b.maxHeight)),
                                  if (panel && hasButtons) strip(Axis.vertical),
                                ],
                              ),
                            ),
                          ),
                          if (!panel && hasButtons) ...[
                            const SizedBox(height: 6),
                            SizedBox(height: 28, child: strip(Axis.horizontal)),
                          ],
                        ],
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              Expanded(child: label),
                              if (!panel && hasButtons) ...[
                                const SizedBox(width: 6),
                                SizedBox(width: 48, height: 24, child: strip(Axis.horizontal)),
                              ],
                            ],
                          ),
                          const SizedBox(height: 6),
                          // Meter, fader and buttons with even space around each.
                          Expanded(
                            child: LayoutBuilder(
                              builder: (context, b) => Column(
                                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  ?meter,
                                  SizedBox(height: 36, child: track(b.maxWidth)),
                                  if (panel && hasButtons) SizedBox(height: 28, child: strip(Axis.horizontal)),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
              ),
            );
          },
        );
      },
    );
  }
}

/// A channel strip's on/off buttons, lit while on. Along [Axis.vertical]
/// they stack in as many columns as the height needs; along
/// [Axis.horizontal] they share one row.
class StripButtons extends StatelessWidget {
  const StripButtons({
    super.key,
    required this.keys,
    required this.values,
    required this.color,
    required this.direction,
    required this.onTap,
  });
  final List<String> keys;
  final Map<String, double> values;

  /// The control's color, used for lit routing buttons.
  final Color color;
  final Axis direction;
  final ValueChanged<String>? onTap;

  static const _gap = 4.0;
  static const _minHeight = 22.0;
  static const _maxHeight = 34.0;
  static const _width = 40.0;

  /// What a button says: `A1`, or `A` when the edition has a single A bus.
  static String labelFor(String key, List<String> keys) {
    if (!VmParam.isRoute(key)) return key;
    final letter = key[0];
    return keys.where((k) => VmParam.isRoute(k) && k[0] == letter).length == 1 ? letter : key;
  }

  Color _litColor(String key) => switch (key) {
    VmParam.mute => Colors.red.shade700,
    VmParam.solo => Colors.amber.shade700,
    VmParam.mono => Colors.blueGrey,
    _ => color,
  };

  Widget _button(BuildContext context, String key) {
    final scheme = Theme.of(context).colorScheme;
    final on = (values[key] ?? 0) >= 0.5;
    final lit = _litColor(key);
    final label = labelFor(key, keys);
    return Semantics(
      button: true,
      toggled: on,
      label: label,
      excludeSemantics: true,
      child: Material(
        color: on ? lit : Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(6),
          side: BorderSide(color: on ? lit : scheme.outline, width: 1.2),
        ),
        child: InkWell(
          key: ValueKey('strip-$key'),
          borderRadius: BorderRadius.circular(6),
          onTap: onTap == null ? null : () => onTap!(key),
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 3),
              child: FittedBox(
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: on ? _onColor(lit) : scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (direction == Axis.horizontal) {
      return Row(
        children: [
          for (final (i, k) in keys.indexed) ...[
            if (i > 0) const SizedBox(width: _gap),
            Expanded(child: _button(context, k)),
          ],
        ],
      );
    }
    return LayoutBuilder(
      builder: (context, box) {
        final n = keys.length;
        final perColumn = ((box.maxHeight + _gap) / (_minHeight + _gap)).floor().clamp(1, n);
        final columns = (n / perColumn).ceil();
        final rows = (n / columns).ceil();
        final height = ((box.maxHeight - _gap * (rows - 1)) / rows).clamp(_minHeight, _maxHeight);
        return Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var c = 0; c < columns; c++) ...[
              if (c > 0) const SizedBox(width: _gap),
              SizedBox(
                width: _width,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final (i, k) in keys.skip(c * rows).take(rows).indexed) ...[
                      if (i > 0) const SizedBox(height: _gap),
                      SizedBox(height: height, child: _button(context, k)),
                    ],
                  ],
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}

/// The fader's knob, with the gain written on it as in Voicemeeter: a dark
/// pill tinted with the control's color, ringed in that color. Built from
/// widgets rather than painted, so its edges and text render crisply.
class FaderHandle extends StatelessWidget {
  const FaderHandle({super.key, required this.text, required this.color});
  final String text;
  final Color color;

  /// The knob's size along the track.
  static const length = 24.0;

  /// A horizontal knob's width, room for the text.
  static const width = 50.0;

  /// Where the knob sits in a track of [size] at [fraction], kept inside the
  /// track and on whole pixels.
  static Rect rect(Size size, double fraction, {required bool vertical}) {
    final long = vertical ? size.height : size.width;
    final cross = vertical ? size.width : size.height;
    final along = vertical ? length : width;
    final start = (fraction * long - along / 2).clamp(0.0, math.max(0.0, long - along)).roundToDouble();
    return vertical
        ? Rect.fromLTWH(0, long - start - along, cross, along)
        : Rect.fromLTWH(start, ((cross - length) / 2).roundToDouble(), along, math.min(cross, length));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: Color.alphaBlend(color.withValues(alpha: 0.28), scheme.surfaceContainerLowest),
        shape: StadiumBorder(side: BorderSide(color: color, width: 2)),
        shadows: const [BoxShadow(color: Colors.black45, blurRadius: 4, offset: Offset(0, 1.5))],
      ),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 5),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              text,
              maxLines: 1,
              style: TextStyle(
                color: scheme.onSurface,
                fontSize: 11,
                fontWeight: FontWeight.w700,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FaderPainter extends CustomPainter {
  _FaderPainter({
    required this.fraction,
    required this.zero,
    required this.color,
    required this.track,
    required this.tick,
    required this.vertical,
  });
  final double? fraction;
  final double zero;
  final Color color;
  final Color track;
  final Color tick;
  final bool vertical;

  @override
  void paint(Canvas canvas, Size size) {
    const groove = 8.0;
    final long = vertical ? size.height : size.width;
    final cross = vertical ? size.width : size.height;
    // Position along the track, from the low end.
    Offset at(double f, double c) => vertical ? Offset(c, long - f * long) : Offset(f * long, c);
    final mid = cross / 2;

    final r = const Radius.circular(groove / 2);
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromPoints(at(0, mid - groove / 2), at(1, mid + groove / 2)), r),
      Paint()..color = track,
    );
    // 0 dB tick.
    canvas.drawLine(
      at(zero, 0),
      at(zero, cross),
      Paint()
        ..color = tick
        ..strokeWidth = 1.5,
    );
    final f = fraction;
    if (f == null) return;
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromPoints(at(0, mid - groove / 2), at(f, mid + groove / 2)), r),
      Paint()..color = color,
    );
  }

  @override
  bool shouldRepaint(_FaderPainter old) =>
      old.fraction != fraction ||
      old.color != color ||
      old.track != track ||
      old.vertical != vertical;
}

/// Two level bars (left, right) on the same dB scale as the fader.
class LevelBars extends StatelessWidget {
  const LevelBars({super.key, required this.level, required this.vertical, this.thickness = 6});
  final ValueListenable<List<double>?> level;
  final bool vertical;
  final double thickness;

  static Color colorFor(double db) => db >= 0
      ? Colors.red
      : db >= -12
      ? Colors.amber
      : Colors.green;

  @override
  Widget build(BuildContext context) {
    final bg = Theme.of(context).colorScheme.surfaceContainerHighest;
    return ValueListenableBuilder<List<double>?>(
      valueListenable: level,
      builder: (context, levels, _) {
        Widget bar(double? db) {
          final f = db == null ? 0.0 : dbFraction(db);
          return Container(
            width: vertical ? thickness : null,
            height: vertical ? null : thickness,
            decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(thickness / 2)),
            alignment: vertical ? Alignment.bottomCenter : Alignment.centerLeft,
            child: FractionallySizedBox(
              heightFactor: vertical ? f : 1,
              widthFactor: vertical ? 1 : f,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: colorFor(db ?? gainMinDb),
                  borderRadius: BorderRadius.circular(thickness / 2),
                ),
              ),
            ),
          );
        }

        final l = levels != null && levels.isNotEmpty ? levels[0] : null;
        final r = levels != null && levels.length > 1 ? levels[1] : l;
        final gap = SizedBox(width: vertical ? 3 : 0, height: vertical ? 0 : 3);
        return vertical
            ? Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [bar(l), gap, bar(r)],
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [bar(l), gap, bar(r)],
              );
      },
    );
  }
}

/// A Voicemeeter level meter on its own.
class MeterTile extends StatelessWidget {
  const MeterTile({super.key, required this.control, required this.level, required this.available});
  final DeckControl control;
  final ValueListenable<List<double>?> level;
  final ValueListenable<bool> available;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ValueListenableBuilder<bool>(
      valueListenable: available,
      builder: (context, ok, _) => Opacity(
        opacity: ok ? 1 : 0.4,
        child: Container(
          decoration: BoxDecoration(color: scheme.surfaceContainerHigh, borderRadius: BorderRadius.circular(_radius)),
          padding: const EdgeInsets.all(8),
          child: LayoutBuilder(
            builder: (context, box) {
              final vertical = box.maxHeight >= box.maxWidth;
              final label = Text(
                control.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
              );
              return vertical
                  ? Column(
                      children: [
                        label,
                        const SizedBox(height: 6),
                        Expanded(child: LevelBars(level: level, vertical: true, thickness: 10)),
                      ],
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        label,
                        const SizedBox(height: 6),
                        Expanded(
                          child: Center(child: LevelBars(level: level, vertical: false, thickness: 8)),
                        ),
                      ],
                    );
            },
          ),
        ),
      ),
    );
  }
}
