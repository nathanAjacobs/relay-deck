import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:relay_protocol/relay_protocol.dart';

import '../state/core_controller.dart';
import 'key_names.dart';

/// Side panel that edits the selected control.
class ControlPanel extends StatelessWidget {
  const ControlPanel({super.key, required this.controller});
  final CoreController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller.selected;
    if (c == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            'Select a control to edit it.\n\n'
            'Every control you save appears in the widget drawer of each paired phone. '
            'The phone chooses where to place it and how big to make it.\n\n'
            'Drag controls to change the order of the drawer.',
            textAlign: TextAlign.center,
            style: TextStyle(color: Theme.of(context).colorScheme.outline),
          ),
        ),
      );
    }
    // Key by id so the text field resets when the selection changes.
    return _Editor(key: ValueKey(c.id), controller: controller, control: c);
  }
}

class _Editor extends StatefulWidget {
  const _Editor({super.key, required this.controller, required this.control});
  final CoreController controller;
  final DeckControl control;

  @override
  State<_Editor> createState() => _EditorState();
}

class _EditorState extends State<_Editor> {
  late final _label = TextEditingController(text: widget.control.label);

  @override
  void dispose() {
    _label.dispose();
    super.dispose();
  }

  void _update(DeckControl c) => widget.controller.updateControl(c);

  /// Changes the kind, and the label with it while it is still the default.
  void _updateKind(DeckControl c, ControlKind kind) {
    final keepLabel = c.label != widget.controller.defaultLabel(c.kind);
    final label = keepLabel ? c.label : widget.controller.defaultLabel(kind);
    if (!keepLabel) _label.text = label;
    _update(c.copyWith(kind: kind, label: label));
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.control;
    final text = Theme.of(context).textTheme;
    final kind = c.kind;
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        Text(switch (kind) {
          ButtonKind() => 'Button',
          VmGainKind() => 'Voicemeeter channel strip',
          VmMuteKind() => 'Voicemeeter mute',
          VmMeterKind() => 'Voicemeeter level meter',
        }, style: text.titleLarge),
        const SizedBox(height: 16),
        TextField(
          controller: _label,
          maxLength: maxLabelChars,
          decoration: const InputDecoration(labelText: 'Label', border: OutlineInputBorder()),
          onChanged: (v) => _update(c.copyWith(label: v)),
        ),
        const SizedBox(height: 8),
        Text('Color', style: text.titleSmall),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final color in defaultButtonColors)
              _Swatch(
                color: color,
                selected: color.toUpperCase() == c.color.toUpperCase(),
                onTap: () => _update(c.copyWith(color: color)),
              ),
          ],
        ),
        const SizedBox(height: 24),
        ...switch (kind) {
          ButtonKind(:final action) => [
            Text('Hotkey', style: text.titleSmall),
            const SizedBox(height: 8),
            HotkeyEditor(
              action: action as HotkeyAction,
              keys: widget.controller.keys,
              onChanged: (a) => _update(c.copyWith(kind: ButtonKind(a))),
            ),
          ],
          VmKind(:final target) => [
            Text(kind is VmMeterKind ? 'Strip or bus to show' : 'Strip or bus to control', style: text.titleSmall),
            const SizedBox(height: 8),
            TargetPicker(
              target: target,
              audio: widget.controller.audio,
              onChanged: (t) => _updateKind(c, switch (kind) {
                VmGainKind(:final meter) => VmGainKind(t, meter: meter),
                VmMuteKind() => VmMuteKind(t),
                VmMeterKind() => VmMeterKind(t),
              }),
            ),
            if (kind is VmGainKind) ...[
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(
                  'A gain fader with mute, solo, mono and buttons routing to each bus. The phone shows '
                  'the buttons your Voicemeeter edition has: Potato has more buses than Banana. '
                  'Make the widget at least two cells wide to see them all.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Show level meter'),
                subtitle: const Text('A live level bar next to the fader.'),
                value: kind.meter,
                onChanged: (on) => _update(c.copyWith(kind: VmGainKind(target, meter: on))),
              ),
            ],
          ],
        },
        const SizedBox(height: 24),
        Row(
          children: [
            if (kind case ButtonKind(:final HotkeyAction action))
              OutlinedButton.icon(
                onPressed: () => _test(context, action),
                icon: const Icon(Icons.play_arrow),
                label: const Text('Test'),
              ),
            const Spacer(),
            TextButton.icon(
              style: TextButton.styleFrom(foregroundColor: Theme.of(context).colorScheme.error),
              onPressed: () => widget.controller.deleteControl(c.id),
              icon: const Icon(Icons.delete_outline),
              label: const Text('Delete'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Text(switch (kind) {
          ButtonKind() => 'Test presses the hotkey after 3 seconds, so you can switch to the window it is meant for.',
          _ => 'Deleting a control also removes it from every phone.',
        }, style: text.bodySmall),
      ],
    );
  }

  Future<void> _test(BuildContext context, HotkeyAction action) async {
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(
      SnackBar(content: Text('Pressing ${action.describe()} in 3 seconds…'), duration: const Duration(seconds: 3)),
    );
    await Future<void>.delayed(const Duration(seconds: 3));
    try {
      await widget.controller.test(action);
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Test failed: $e')));
    }
  }
}

/// Picks a Voicemeeter strip or bus, named as the running Voicemeeter names them.
class TargetPicker extends StatelessWidget {
  const TargetPicker({super.key, required this.target, required this.audio, required this.onChanged});
  final VmTarget target;
  final AudioStatus audio;
  final ValueChanged<VmTarget> onChanged;

  List<AudioChannel> _channels(VmChannelKind kind) =>
      kind == VmChannelKind.strip ? audio.strips : audio.buses;

  @override
  Widget build(BuildContext context) {
    final connected = audio.state == AudioState.connected;
    final channels = _channels(target.kind);
    final count = connected ? channels.length : vmMaxIndex + 1;
    String name(int i) => connected && i < channels.length ? channels[i].display : '${VmTarget(target.kind, i)}';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SegmentedButton<VmChannelKind>(
          segments: const [
            ButtonSegment(value: VmChannelKind.strip, label: Text('Input strip'), icon: Icon(Icons.mic)),
            ButtonSegment(value: VmChannelKind.bus, label: Text('Output bus'), icon: Icon(Icons.speaker)),
          ],
          selected: {target.kind},
          onSelectionChanged: (s) {
            final kind = s.single;
            final max = connected ? _channels(kind).length - 1 : vmMaxIndex;
            onChanged(VmTarget(kind, target.index.clamp(0, max < 0 ? 0 : max)));
          },
        ),
        const SizedBox(height: 12),
        DropdownButtonFormField<int>(
          key: ValueKey(target.kind),
          initialValue: target.index,
          isExpanded: true,
          decoration: InputDecoration(labelText: target.kind == VmChannelKind.strip ? 'Strip' : 'Bus', border: const OutlineInputBorder()),
          items: [
            for (var i = 0; i < count; i++) DropdownMenuItem(value: i, child: Text(name(i))),
            if (target.index >= count)
              DropdownMenuItem(value: target.index, child: Text('$target (not in this edition)')),
          ],
          onChanged: (i) {
            if (i != null) onChanged(VmTarget(target.kind, i));
          },
        ),
        const SizedBox(height: 8),
        Text(switch (audio.state) {
          AudioState.connected => 'Names come from ${audio.edition?.label ?? 'Voicemeeter'}.',
          AudioState.notRunning => 'Voicemeeter is not running. Start it to see your strip and bus names.',
          AudioState.notInstalled => 'Voicemeeter is not installed on this PC, so these controls will not work yet.',
        }, style: Theme.of(context).textTheme.bodySmall),
      ],
    );
  }
}

class _Swatch extends StatelessWidget {
  const _Swatch({required this.color, required this.selected, required this.onTap});
  final String color;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = Color(0xFF000000 | int.parse(color.substring(1), radix: 16));
    return InkWell(
      onTap: onTap,
      customBorder: const CircleBorder(),
      child: Container(
        width: 32,
        height: 32,
        decoration: BoxDecoration(
          color: c,
          shape: BoxShape.circle,
          border: selected ? Border.all(color: Theme.of(context).colorScheme.onSurface, width: 3) : null,
        ),
      ),
    );
  }
}

/// Modifier chips, a key picker and a "record" field.
class HotkeyEditor extends StatefulWidget {
  const HotkeyEditor({super.key, required this.action, required this.keys, required this.onChanged});
  final HotkeyAction action;
  final List<KeyInfo> keys;
  final ValueChanged<HotkeyAction> onChanged;

  @override
  State<HotkeyEditor> createState() => _HotkeyEditorState();
}

class _HotkeyEditorState extends State<HotkeyEditor> {
  final _recordFocus = FocusNode();
  var _recording = false;

  @override
  void initState() {
    super.initState();
    _recordFocus.addListener(() => setState(() => _recording = _recordFocus.hasFocus));
  }

  @override
  void dispose() {
    _recordFocus.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.handled;
    final name = physicalKeyNames[event.physicalKey];
    if (name == null || !widget.keys.any((k) => k.name == name)) return KeyEventResult.handled;
    final hk = HardwareKeyboard.instance;
    widget.onChanged(
      HotkeyAction(
        modifiers: [
          if (hk.isControlPressed) Modifier.ctrl,
          if (hk.isAltPressed) Modifier.alt,
          if (hk.isShiftPressed) Modifier.shift,
          if (hk.isMetaPressed) Modifier.win,
        ],
        key: name,
      ),
    );
    node.unfocus();
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.action;
    final scheme = Theme.of(context).colorScheme;
    final groups = <String, List<KeyInfo>>{};
    for (final k in widget.keys) {
      groups.putIfAbsent(k.group, () => []).add(k);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Focus(
          focusNode: _recordFocus,
          onKeyEvent: _onKey,
          child: GestureDetector(
            onTap: () => _recording ? _recordFocus.unfocus() : _recordFocus.requestFocus(),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
              decoration: BoxDecoration(
                border: Border.all(color: _recording ? scheme.primary : scheme.outline, width: _recording ? 2 : 1),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Row(
                children: [
                  Icon(_recording ? Icons.fiber_manual_record : Icons.keyboard, color: _recording ? Colors.red : null),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      _recording ? 'Press the shortcut…' : a.describe(),
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                  Text(_recording ? 'Cancel' : 'Record', style: TextStyle(color: scheme.primary)),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          children: [
            for (final m in Modifier.values)
              FilterChip(
                label: Text(m.label),
                selected: a.modifiers.contains(m),
                onSelected: (on) => widget.onChanged(
                  a.copyWith(modifiers: on ? [...a.modifiers, m] : a.modifiers.where((x) => x != m).toList()),
                ),
              ),
          ],
        ),
        const SizedBox(height: 12),
        DropdownButtonFormField<String>(
          initialValue: widget.keys.any((k) => k.name == a.key) ? a.key : null,
          isExpanded: true,
          menuMaxHeight: 400,
          decoration: const InputDecoration(labelText: 'Key', border: OutlineInputBorder()),
          items: [
            for (final g in groups.entries)
              for (final k in g.value) DropdownMenuItem(value: k.name, child: Text('${k.name}   ·  ${g.key}')),
          ],
          onChanged: (k) {
            if (k != null) widget.onChanged(a.copyWith(key: k));
          },
        ),
        const SizedBox(height: 8),
        Text(
          'Some Windows shortcuts (like Win+L) are taken by Windows before they can be recorded; use the chips instead.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }
}
