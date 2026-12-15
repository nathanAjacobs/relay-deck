import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:relay_protocol/relay_protocol.dart';

import '../state/core_controller.dart';
import 'key_names.dart';
import 'macro_editor.dart';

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
          ButtonKind(action: HotkeyAction()) => 'Hotkey',
          ButtonKind(action: LaunchAction()) => 'Program launcher',
          ButtonKind(action: FocusAction()) => 'Window switcher',
          VmGainKind() => 'Voicemeeter channel strip',
          VmMuteKind() => 'Voicemeeter mute',
          VmMeterKind() => 'Voicemeeter level meter',
          ObsSceneKind() => 'OBS scene',
          ObsRecordKind() => 'OBS record',
          ObsStreamKind() => 'OBS stream',
          ObsMuteKind() => 'OBS mute',
          ObsVisibilityKind() => 'OBS show/hide source',
          MacroKind() => 'Macro',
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
            Text(switch (action) {
              HotkeyAction() => 'Shortcut to press when tapped',
              LaunchAction() => 'Program to run when tapped',
              FocusAction() => 'Window to bring to the front when tapped',
            }, style: text.titleSmall),
            const SizedBox(height: 8),
            switch (action) {
              HotkeyAction() => HotkeyEditor(
                action: action,
                keys: widget.controller.keys,
                onChanged: (a) => _update(c.copyWith(kind: ButtonKind(a))),
              ),
              LaunchAction() => LaunchEditor(
                action: action,
                onChanged: (a) => _update(c.copyWith(kind: ButtonKind(a))),
              ),
              FocusAction() => FocusEditor(
                action: action,
                listWindows: widget.controller.listWindows,
                onChanged: (a) => _updateKind(c, ButtonKind(a)),
              ),
            },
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
          ObsSceneKind(:final scene) => [
            Text('Scene to switch to', style: text.titleSmall),
            const SizedBox(height: 8),
            ObsNamePicker(
              key: const ValueKey('scene'),
              name: scene,
              names: widget.controller.obs.scenes,
              label: 'Scene',
              obs: widget.controller.obs,
              onChanged: (n) => _updateKind(c, ObsSceneKind(n)),
            ),
            _obsHint(context, 'Tapping it makes this the program scene. It lights up while the scene is live.'),
          ],
          ObsMuteKind(:final input) => [
            Text('Audio source to mute', style: text.titleSmall),
            const SizedBox(height: 8),
            ObsNamePicker(
              key: const ValueKey('input'),
              name: input,
              names: widget.controller.obs.inputs,
              label: 'Audio source',
              obs: widget.controller.obs,
              onChanged: (n) => _updateKind(c, ObsMuteKind(n)),
            ),
          ],
          ObsVisibilityKind(:final scene, :final source) => [
            Text('Scene', style: text.titleSmall),
            const SizedBox(height: 8),
            ObsNamePicker(
              key: const ValueKey('visibility-scene'),
              name: scene,
              names: widget.controller.obs.scenes,
              label: 'Scene',
              obs: widget.controller.obs,
              onChanged: (n) {
                // Keep the source if the new scene has it too, otherwise take its top one.
                final sources = widget.controller.obs.sceneSources[n] ?? const [];
                final keep = sources.isEmpty || sources.any((s) => s.name == source);
                _updateKind(c, ObsVisibilityKind(n, keep ? source : sources.first.name));
              },
            ),
            const SizedBox(height: 16),
            Text('Source or group to show and hide', style: text.titleSmall),
            const SizedBox(height: 8),
            ObsNamePicker(
              // Rebuilt per scene, as each scene has its own sources.
              key: ValueKey(('visibility-source', scene, source)),
              name: source,
              names: [for (final s in widget.controller.obs.sceneSources[scene] ?? const <ObsSource>[]) s.name],
              display: {
                for (final s in widget.controller.obs.sceneSources[scene] ?? const <ObsSource>[])
                  if (s.group) s.name: '${s.name} (group)',
              },
              label: 'Source',
              obs: widget.controller.obs,
              onChanged: (n) => _updateKind(c, ObsVisibilityKind(scene, n)),
            ),
            _obsHint(
              context,
              'Each scene has its own copy of a source, so this shows and hides it in this scene only. '
              'Sources inside groups are not listed; you can show and hide a whole group.',
            ),
          ],
          MacroKind(:final steps) => [
            Text('Steps to run when tapped', style: text.titleSmall),
            const SizedBox(height: 8),
            MacroEditor(
              steps: steps,
              controller: widget.controller,
              onChanged: (s) => _update(c.copyWith(kind: MacroKind(s))),
            ),
          ],
          ObsRecordKind() => [_obsHint(context, 'Starts recording, or stops it. It lights up while OBS is recording.')],
          ObsStreamKind() => [
            _obsHint(
              context,
              'Starts streaming, or stops it. It lights up while you are live, so place it where it is not tapped by accident.',
            ),
          ],
        },
        const SizedBox(height: 24),
        Row(
          children: [
            if (kind case ButtonKind(:final action))
              OutlinedButton.icon(
                onPressed: (action is LaunchAction && action.program.trim().isEmpty) ||
                        (action is FocusAction && !action.isComplete)
                    ? null
                    : () => _test(context, action),
                icon: const Icon(Icons.play_arrow),
                label: const Text('Test'),
              ),
            if (kind case MacroKind())
              OutlinedButton.icon(
                onPressed: kind.isComplete ? () => _testMacro(context, kind) : null,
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
          ButtonKind(action: HotkeyAction()) =>
            'Test presses the hotkey after 3 seconds, so you can switch to the window it is meant for.',
          ButtonKind(action: LaunchAction()) => 'Test runs the program on this PC now.',
          ButtonKind(action: FocusAction()) => 'Test brings the window to the front now.',
          MacroKind(:final hasHotkey) => hasHotkey
              ? 'Test runs every step on this PC after 3 seconds, so you can switch to the window its hotkeys are meant for.'
              : 'Test runs every step on this PC now.',
          _ => 'Deleting a control also removes it from every phone.',
        }, style: text.bodySmall),
      ],
    );
  }

  Widget _obsHint(BuildContext context, String text) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: Text(
      widget.controller.obs.state == ObsState.connected
          ? text
          : '$text\n\nRelay Deck is not connected to OBS. Set it up on the OBS page.',
      style: Theme.of(context).textTheme.bodySmall,
    ),
  );

  Future<void> _testMacro(BuildContext context, MacroKind kind) async {
    final messenger = ScaffoldMessenger.of(context);
    if (kind.hasHotkey) {
      messenger.showSnackBar(
        const SnackBar(content: Text('Running the macro in 3 seconds…'), duration: Duration(seconds: 3)),
      );
      await Future<void>.delayed(const Duration(seconds: 3));
    }
    try {
      await widget.controller.testMacro(kind.steps);
      messenger.showSnackBar(const SnackBar(content: Text('The macro ran to the end.')));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Test failed: $e')));
    }
  }

  Future<void> _test(BuildContext context, ButtonAction action) async {
    final messenger = ScaffoldMessenger.of(context);
    if (action is HotkeyAction) {
      messenger.showSnackBar(
        SnackBar(content: Text('Pressing ${action.describe()} in 3 seconds…'), duration: const Duration(seconds: 3)),
      );
      await Future<void>.delayed(const Duration(seconds: 3));
    }
    try {
      await widget.controller.test(action);
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Test failed: $e')));
    }
  }
}

/// Picks an OBS scene or audio source: from OBS's list while connected, or
/// typed in otherwise.
class ObsNamePicker extends StatefulWidget {
  const ObsNamePicker({
    super.key,
    required this.name,
    required this.names,
    required this.label,
    required this.obs,
    required this.onChanged,
    this.display = const {},
  });
  final String name;
  final List<String> names;

  /// What to show instead of a name, e.g. `Alerts (group)`.
  final Map<String, String> display;
  final String label;
  final ObsStatus obs;
  final ValueChanged<String> onChanged;

  @override
  State<ObsNamePicker> createState() => _ObsNamePickerState();
}

class _ObsNamePickerState extends State<ObsNamePicker> {
  late final _field = TextEditingController(text: widget.name);

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final names = widget.names;
    if (widget.obs.state != ObsState.connected || names.isEmpty) {
      return TextField(
        controller: _field,
        maxLength: maxObsNameChars,
        decoration: InputDecoration(
          labelText: widget.label,
          helperText: 'Type it exactly as OBS shows it.',
          border: const OutlineInputBorder(),
        ),
        onChanged: (v) {
          if (v.trim().isNotEmpty) widget.onChanged(v);
        },
      );
    }
    return DropdownButtonFormField<String>(
      initialValue: widget.name,
      isExpanded: true,
      menuMaxHeight: 400,
      decoration: InputDecoration(labelText: widget.label, border: const OutlineInputBorder()),
      items: [
        for (final n in names) DropdownMenuItem(value: n, child: Text(widget.display[n] ?? n)),
        if (!names.contains(widget.name))
          DropdownMenuItem(value: widget.name, child: Text('${widget.name} (not in OBS)')),
      ],
      onChanged: (n) {
        if (n != null) {
          _field.text = n;
          widget.onChanged(n);
        }
      },
    );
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

/// The program to run, its arguments and the folder it starts in.
class LaunchEditor extends StatefulWidget {
  const LaunchEditor({super.key, required this.action, required this.onChanged});
  final LaunchAction action;
  final ValueChanged<LaunchAction> onChanged;

  @override
  State<LaunchEditor> createState() => _LaunchEditorState();
}

class _LaunchEditorState extends State<LaunchEditor> {
  late final _program = TextEditingController(text: widget.action.program);
  late final _arguments = TextEditingController(text: widget.action.arguments);
  late final _workingDir = TextEditingController(text: widget.action.workingDir);

  @override
  void dispose() {
    _program.dispose();
    _arguments.dispose();
    _workingDir.dispose();
    super.dispose();
  }

  /// The folder a picker opens in: where the given path is, if it exists.
  static String? _folderOf(String path, {bool isFolder = false}) {
    final p = path.trim().replaceAll('"', '');
    if (p.isEmpty || !p.startsWith(RegExp(r'[A-Za-z]:\\|\\\\'))) return null;
    final dir = isFolder ? p : File(p).parent.path;
    return Directory(dir).existsSync() ? dir : null;
  }

  Future<void> _pickProgram() async {
    final file = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(label: 'Programs', extensions: ['exe', 'bat', 'cmd', 'lnk', 'url']),
        XTypeGroup(label: 'All files'),
      ],
      initialDirectory: _folderOf(widget.action.program),
      confirmButtonText: 'Choose',
    );
    if (file == null || !mounted) return;
    _program.text = file.path;
    widget.onChanged(widget.action.copyWith(program: file.path));
  }

  Future<void> _pickFolder() async {
    final dir = await getDirectoryPath(
      initialDirectory: _folderOf(widget.action.workingDir, isFolder: true) ?? _folderOf(widget.action.program),
      confirmButtonText: 'Choose',
    );
    if (dir == null || !mounted) return;
    _workingDir.text = dir;
    widget.onChanged(widget.action.copyWith(workingDir: dir));
  }

  /// A text field with a Browse button beside it.
  Widget _withBrowse(Widget field, String tooltip, VoidCallback onBrowse) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Expanded(child: field),
      const SizedBox(width: 8),
      Padding(
        padding: const EdgeInsets.only(top: 4),
        child: OutlinedButton.icon(
          onPressed: onBrowse,
          icon: const Icon(Icons.folder_open),
          label: const Text('Browse…'),
          style: OutlinedButton.styleFrom(minimumSize: const Size(0, 48)),
        ).withTooltip(tooltip),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final a = widget.action;
    final empty = a.program.trim().isEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _withBrowse(
          TextField(
            controller: _program,
            maxLength: maxPathChars,
            decoration: InputDecoration(
              labelText: 'Program',
              hintText: r'C:\Program Files\obs-studio\bin\64bit\obs64.exe',
              helperText: 'A path, a name on PATH like notepad, a document, a shortcut or a URL.',
              errorText: empty ? 'Enter the program to run.' : null,
              border: const OutlineInputBorder(),
            ),
            onChanged: (v) => widget.onChanged(a.copyWith(program: v)),
          ),
          'Choose a program or file',
          _pickProgram,
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _arguments,
          maxLength: maxArgumentsChars,
          decoration: const InputDecoration(
            labelText: 'Arguments',
            hintText: '--startrecording --scene "Gameplay"',
            helperText: 'Passed as typed. Quote an argument that has spaces.',
            border: OutlineInputBorder(),
          ),
          onChanged: (v) => widget.onChanged(widget.action.copyWith(arguments: v)),
        ),
        const SizedBox(height: 8),
        _withBrowse(
          TextField(
            controller: _workingDir,
            maxLength: maxPathChars,
            decoration: const InputDecoration(
              labelText: 'Start in (optional)',
              helperText: "Leave empty to start in the program's own folder.",
              border: OutlineInputBorder(),
            ),
            onChanged: (v) => widget.onChanged(widget.action.copyWith(workingDir: v)),
          ),
          'Choose the folder it starts in',
          _pickFolder,
        ),
        const SizedBox(height: 8),
        Text(
          r'You can also paste a path. Variables like %USERPROFILE% work in the program and folder.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }
}

/// The window a focus button brings forward: picked from the open windows,
/// or matched by program and title.
class FocusEditor extends StatefulWidget {
  const FocusEditor({super.key, required this.action, required this.listWindows, required this.onChanged});
  final FocusAction action;
  final Future<List<WindowInfo>> Function() listWindows;
  final ValueChanged<FocusAction> onChanged;

  @override
  State<FocusEditor> createState() => _FocusEditorState();
}

class _FocusEditorState extends State<FocusEditor> {
  late final _program = TextEditingController(text: widget.action.program);
  late final _title = TextEditingController(text: widget.action.title);

  @override
  void dispose() {
    _program.dispose();
    _title.dispose();
    super.dispose();
  }

  Future<void> _pick() async {
    final messenger = ScaffoldMessenger.of(context);
    final List<WindowInfo> windows;
    try {
      windows = await widget.listWindows();
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Could not list windows: $e')));
      return;
    }
    if (!mounted) return;
    final picked = await showDialog<WindowInfo>(
      context: context,
      builder: (context) => _WindowPickerDialog(windows: windows),
    );
    if (picked == null || !mounted) return;
    // Store apps all run in ApplicationFrameHost, so only the title tells
    // them apart. Otherwise the program is steadier than a title.
    final name = picked.programName;
    final byTitle = name.isEmpty || name.toLowerCase() == 'applicationframehost.exe';
    final action = byTitle ? FocusAction(title: picked.title) : FocusAction(program: name);
    _program.text = action.program;
    _title.text = action.title;
    widget.onChanged(action);
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.action;
    final missing = !a.isComplete;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        OutlinedButton.icon(
          onPressed: _pick,
          icon: const Icon(Icons.web_asset),
          label: const Text('Pick an open window…'),
          style: OutlinedButton.styleFrom(minimumSize: const Size(0, 48)),
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _program,
          maxLength: maxPathChars,
          decoration: InputDecoration(
            labelText: 'Program',
            hintText: 'chrome.exe',
            helperText: 'Its executable name or full path. Leave empty to match any program.',
            errorText: missing ? 'Enter a program, a title, or both.' : null,
            border: const OutlineInputBorder(),
          ),
          onChanged: (v) => widget.onChanged(widget.action.copyWith(program: v)),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _title,
          maxLength: maxTitleChars,
          decoration: const InputDecoration(
            labelText: 'Title contains (optional)',
            hintText: 'Discord',
            helperText: 'Part of the window title. Leave empty to match any title.',
            border: OutlineInputBorder(),
          ),
          onChanged: (v) => widget.onChanged(widget.action.copyWith(title: v)),
        ),
        const SizedBox(height: 8),
        Text(
          'Case does not matter. If the window is minimized it is restored. When several windows match, '
          'tapping again while one is in front brings the next one forward. Windows run as administrator '
          'may not come forward unless Relay Deck does too.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }
}

/// Lists the open windows to pick one, with a filter box.
class _WindowPickerDialog extends StatefulWidget {
  const _WindowPickerDialog({required this.windows});
  final List<WindowInfo> windows;

  @override
  State<_WindowPickerDialog> createState() => _WindowPickerDialogState();
}

class _WindowPickerDialogState extends State<_WindowPickerDialog> {
  var _filter = '';

  @override
  Widget build(BuildContext context) {
    final f = _filter.trim().toLowerCase();
    final shown = [
      for (final w in widget.windows)
        if (f.isEmpty || w.title.toLowerCase().contains(f) || w.programName.toLowerCase().contains(f)) w,
    ];
    return AlertDialog(
      title: const Text('Pick a window'),
      content: SizedBox(
        width: 480,
        height: 420,
        child: Column(
          children: [
            TextField(
              autofocus: true,
              decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'Filter', border: OutlineInputBorder()),
              onChanged: (v) => setState(() => _filter = v),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: shown.isEmpty
                  ? const Center(child: Text('No open windows match.'))
                  : ListView(
                      children: [
                        for (final w in shown)
                          ListTile(
                            title: Text(w.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                            subtitle: Text(w.programName.isEmpty ? 'Unknown program' : w.programName),
                            onTap: () => Navigator.of(context).pop(w),
                          ),
                      ],
                    ),
            ),
          ],
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel'))],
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

extension on Widget {
  Widget withTooltip(String message) => Tooltip(message: message, child: this);
}
