import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:relay_protocol/relay_protocol.dart';

import '../state/core_controller.dart';
import 'control_panel.dart';

IconData stepIcon(MacroStep step) => switch (step) {
  ActionStep(action: HotkeyAction()) => Icons.keyboard,
  ActionStep(action: LaunchAction()) => Icons.launch,
  ActionStep(action: FocusAction()) => Icons.flip_to_front,
  DelayStep() => Icons.hourglass_empty,
  ObsSceneStep() => Icons.videocam_outlined,
  ObsRecordStep() => Icons.fiber_manual_record,
  ObsStreamStep() => Icons.sensors,
  ObsMuteStep() => Icons.mic_off,
  ObsVisibilityStep() => Icons.visibility_outlined,
  VmMuteStep() => Icons.volume_off,
};

/// The steps of a macro: a list to reorder, expand and edit, and a menu to
/// add more.
class MacroEditor extends StatefulWidget {
  const MacroEditor({super.key, required this.steps, required this.controller, required this.onChanged});
  final List<MacroStep> steps;
  final CoreController controller;
  final ValueChanged<List<MacroStep>> onChanged;

  @override
  State<MacroEditor> createState() => _MacroEditorState();
}

class _MacroEditorState extends State<MacroEditor> {
  /// A key per step that follows it when it moves, so its text fields keep
  /// what is typed in them.
  late List<int> _keys = [for (var i = 0; i < widget.steps.length; i++) i];
  late int _nextKey = widget.steps.length;

  /// The key of the step being edited, if any.
  int? _open;

  @override
  void didUpdateWidget(MacroEditor old) {
    super.didUpdateWidget(old);
    // Changed from outside (a revert): start over.
    if (widget.steps.length != _keys.length) {
      _keys = [for (var i = 0; i < widget.steps.length; i++) _nextKey + i];
      _nextKey += widget.steps.length;
      _open = null;
    }
  }

  void _replace(int i, MacroStep step) => widget.onChanged([...widget.steps]..[i] = step);

  void _add(MacroStep step) {
    final key = _nextKey++;
    setState(() {
      _keys = [..._keys, key];
      _open = key;
    });
    widget.onChanged([...widget.steps, step]);
  }

  void _remove(int i) {
    setState(() => _keys = [..._keys]..removeAt(i));
    widget.onChanged([...widget.steps]..removeAt(i));
  }

  void _move(int i, int to) {
    setState(() {
      final k = [..._keys];
      k.insert(to, k.removeAt(i));
      _keys = k;
    });
    final s = [...widget.steps];
    s.insert(to, s.removeAt(i));
    widget.onChanged(s);
  }

  @override
  Widget build(BuildContext context) {
    final steps = widget.steps;
    final full = steps.length >= maxMacroSteps;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (steps.isEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              'No steps yet. Add the first one below.',
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        for (final (i, step) in steps.indexed)
          _StepCard(
            key: ValueKey(_keys[i]),
            index: i,
            count: steps.length,
            step: step,
            open: _open == _keys[i],
            controller: widget.controller,
            onToggle: () => setState(() => _open = _open == _keys[i] ? null : _keys[i]),
            onChanged: (s) => _replace(i, s),
            onMove: (to) => _move(i, to),
            onRemove: () => _remove(i),
          ),
        const SizedBox(height: 4),
        _AddStepMenu(controller: widget.controller, enabled: !full, onAdd: _add),
        const SizedBox(height: 8),
        Text(
          'Steps run in order, each after the one before has finished. If a step fails, the rest are skipped. '
          'Mute and record steps can turn things on, off, or over: turning on what is already on does nothing.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }
}

class _AddStepMenu extends StatelessWidget {
  const _AddStepMenu({required this.controller, required this.enabled, required this.onAdd});
  final CoreController controller;
  final bool enabled;
  final ValueChanged<MacroStep> onAdd;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    MenuItemButton item(String label, MacroStep Function() make) {
      return MenuItemButton(
        leadingIcon: Icon(stepIcon(make())),
        onPressed: () => onAdd(make()),
        child: Text(label),
      );
    }

    return MenuAnchor(
      menuChildren: [
        item('Press a hotkey', () => const ActionStep(HotkeyAction(modifiers: [Modifier.ctrl], key: 'C'))),
        item('Run a program', () => const ActionStep(LaunchAction(program: ''))),
        item('Switch to a window', () => const ActionStep(FocusAction())),
        item('Wait', () => const DelayStep(500)),
        const Divider(),
        item('OBS: switch scene', () => ObsSceneStep(c.newSceneKind().scene)),
        item('OBS: record', () => const ObsRecordStep(SwitchMode.on)),
        item('OBS: stream', () => const ObsStreamStep(SwitchMode.on)),
        item('OBS: mute', () => ObsMuteStep(c.newMuteKind().input, SwitchMode.on)),
        item('OBS: show/hide source', () {
          final v = c.newVisibilityKind();
          return ObsVisibilityStep(v.scene, v.source, SwitchMode.on);
        }),
        const Divider(),
        item('Voicemeeter: mute', () => const VmMuteStep(VmTarget.strip(0), SwitchMode.on)),
      ],
      builder: (context, menu, _) => OutlinedButton.icon(
        onPressed: enabled ? () => menu.isOpen ? menu.close() : menu.open() : null,
        icon: const Icon(Icons.add),
        label: Text(enabled ? 'Add step' : 'At most $maxMacroSteps steps'),
        style: OutlinedButton.styleFrom(minimumSize: const Size(0, 44)),
      ),
    );
  }
}

class _StepCard extends StatelessWidget {
  const _StepCard({
    super.key,
    required this.index,
    required this.count,
    required this.step,
    required this.open,
    required this.controller,
    required this.onToggle,
    required this.onChanged,
    required this.onMove,
    required this.onRemove,
  });
  final int index;
  final int count;
  final MacroStep step;
  final bool open;
  final CoreController controller;
  final VoidCallback onToggle;
  final ValueChanged<MacroStep> onChanged;
  final ValueChanged<int> onMove;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    const dense = VisualDensity.compact;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: step.isComplete ? scheme.outlineVariant : scheme.error),
      ),
      elevation: 0,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 4, 4, 4),
              child: Row(
                children: [
                  CircleAvatar(
                    radius: 11,
                    backgroundColor: scheme.secondaryContainer,
                    child: Text('${index + 1}', style: TextStyle(fontSize: 11, color: scheme.onSecondaryContainer)),
                  ),
                  const SizedBox(width: 8),
                  Icon(stepIcon(step), size: 18),
                  const SizedBox(width: 8),
                  Expanded(child: Text(step.describe(), maxLines: 2, overflow: TextOverflow.ellipsis)),
                  IconButton(
                    visualDensity: dense,
                    tooltip: 'Move up',
                    onPressed: index > 0 ? () => onMove(index - 1) : null,
                    icon: const Icon(Icons.arrow_upward, size: 18),
                  ),
                  IconButton(
                    visualDensity: dense,
                    tooltip: 'Move down',
                    onPressed: index < count - 1 ? () => onMove(index + 1) : null,
                    icon: const Icon(Icons.arrow_downward, size: 18),
                  ),
                  IconButton(
                    visualDensity: dense,
                    tooltip: 'Remove step',
                    onPressed: onRemove,
                    icon: const Icon(Icons.close, size: 18),
                  ),
                ],
              ),
            ),
          ),
          if (open)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
              child: _StepFields(step: step, controller: controller, onChanged: onChanged),
            ),
        ],
      ),
    );
  }
}

/// The fields of one step.
class _StepFields extends StatelessWidget {
  const _StepFields({required this.step, required this.controller, required this.onChanged});
  final MacroStep step;
  final CoreController controller;
  final ValueChanged<MacroStep> onChanged;

  @override
  Widget build(BuildContext context) {
    final obs = controller.obs;
    final s = step;
    Widget mode(SwitchMode value, (String, String) labels, ValueChanged<SwitchMode> onMode) =>
        _ModePicker(mode: value, onLabel: labels.$1, offLabel: labels.$2, onChanged: onMode);
    return switch (s) {
      ActionStep(:final action) => switch (action) {
        HotkeyAction() => HotkeyEditor(
          action: action,
          keys: controller.keys,
          onChanged: (a) => onChanged(ActionStep(a)),
        ),
        LaunchAction() => LaunchEditor(action: action, onChanged: (a) => onChanged(ActionStep(a))),
        FocusAction() => FocusEditor(
          action: action,
          listWindows: controller.listWindows,
          onChanged: (a) => onChanged(ActionStep(a)),
        ),
      },
      DelayStep(:final ms) => _DelayField(ms: ms, onChanged: (v) => onChanged(DelayStep(v))),
      ObsSceneStep(:final scene) => ObsNamePicker(
        name: scene,
        names: obs.scenes,
        label: 'Scene',
        obs: obs,
        onChanged: (n) => onChanged(ObsSceneStep(n)),
      ),
      ObsRecordStep(mode: final m) => mode(m, ('Start', 'Stop'), (v) => onChanged(ObsRecordStep(v))),
      ObsStreamStep(mode: final m) => mode(m, ('Start', 'Stop'), (v) => onChanged(ObsStreamStep(v))),
      ObsMuteStep(:final input, mode: final m) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ObsNamePicker(
            name: input,
            names: obs.inputs,
            label: 'Audio source',
            obs: obs,
            onChanged: (n) => onChanged(ObsMuteStep(n, m)),
          ),
          const SizedBox(height: 12),
          mode(m, ('Mute', 'Unmute'), (v) => onChanged(ObsMuteStep(input, v))),
        ],
      ),
      ObsVisibilityStep(:final scene, :final source, mode: final m) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ObsNamePicker(
            name: scene,
            names: obs.scenes,
            label: 'Scene',
            obs: obs,
            onChanged: (n) {
              final sources = obs.sceneSources[n] ?? const [];
              final keep = sources.isEmpty || sources.any((x) => x.name == source);
              onChanged(ObsVisibilityStep(n, keep ? source : sources.first.name, m));
            },
          ),
          const SizedBox(height: 12),
          ObsNamePicker(
            key: ValueKey(('step-source', scene)),
            name: source,
            names: [for (final x in obs.sceneSources[scene] ?? const <ObsSource>[]) x.name],
            display: {
              for (final x in obs.sceneSources[scene] ?? const <ObsSource>[])
                if (x.group) x.name: '${x.name} (group)',
            },
            label: 'Source',
            obs: obs,
            onChanged: (n) => onChanged(ObsVisibilityStep(scene, n, m)),
          ),
          const SizedBox(height: 12),
          mode(m, ('Show', 'Hide'), (v) => onChanged(ObsVisibilityStep(scene, source, v))),
        ],
      ),
      VmMuteStep(:final target, mode: final m) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TargetPicker(target: target, audio: controller.audio, onChanged: (t) => onChanged(VmMuteStep(t, m))),
          const SizedBox(height: 12),
          mode(m, ('Mute', 'Unmute'), (v) => onChanged(VmMuteStep(target, v))),
        ],
      ),
    };
  }
}

/// On, off, or toggle, named for what is switched.
class _ModePicker extends StatelessWidget {
  const _ModePicker({required this.mode, required this.onLabel, required this.offLabel, required this.onChanged});
  final SwitchMode mode;
  final String onLabel;
  final String offLabel;
  final ValueChanged<SwitchMode> onChanged;

  @override
  Widget build(BuildContext context) => SegmentedButton<SwitchMode>(
    showSelectedIcon: false,
    segments: [
      ButtonSegment(value: SwitchMode.on, label: Text(onLabel)),
      ButtonSegment(value: SwitchMode.off, label: Text(offLabel)),
      const ButtonSegment(value: SwitchMode.toggle, label: Text('Toggle')),
    ],
    selected: {mode},
    onSelectionChanged: (s) => onChanged(s.single),
  );
}

/// How long to wait, in seconds, with a few common choices.
class _DelayField extends StatefulWidget {
  const _DelayField({required this.ms, required this.onChanged});
  final int ms;
  final ValueChanged<int> onChanged;

  @override
  State<_DelayField> createState() => _DelayFieldState();
}

class _DelayFieldState extends State<_DelayField> {
  late final _text = TextEditingController(text: _format(widget.ms));
  String? _error;

  static String _format(int ms) => (ms / 1000).toString().replaceFirst(RegExp(r'\.0$'), '');

  void _set(String v) {
    final seconds = double.tryParse(v.trim().replaceAll(',', '.'));
    final ms = seconds == null ? null : (seconds * 1000).round();
    if (ms == null || ms < 0 || ms > maxMacroDelayMs) {
      setState(() => _error = 'Enter 0 to ${maxMacroDelayMs ~/ 1000} seconds.');
      return;
    }
    setState(() => _error = null);
    widget.onChanged(ms);
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      TextField(
        controller: _text,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.,]'))],
        decoration: InputDecoration(
          labelText: 'Wait',
          suffixText: 'seconds',
          errorText: _error,
          border: const OutlineInputBorder(),
        ),
        onChanged: _set,
      ),
      const SizedBox(height: 8),
      Wrap(
        spacing: 8,
        children: [
          for (final ms in const [100, 250, 500, 1000, 2000, 5000])
            ChoiceChip(
              label: Text(DelayStep.formatDelay(ms)),
              selected: widget.ms == ms,
              onSelected: (_) {
                _text.text = _format(ms);
                _set(_text.text);
              },
            ),
        ],
      ),
    ],
  );
}
