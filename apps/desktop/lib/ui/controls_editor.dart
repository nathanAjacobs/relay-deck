import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:relay_protocol/relay_protocol.dart';

import '../state/core_controller.dart';
import 'control_panel.dart';

/// The control library: everything phones can place. Phones choose where.
class ControlsEditor extends StatelessWidget {
  const ControlsEditor({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.watch<CoreController>();
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.keyS, control: true): () => _save(context, c)},
      child: Focus(
        autofocus: true,
        child: Row(
          children: [
            Expanded(
              child: Column(
                children: [
                  _Toolbar(controller: c),
                  const Divider(height: 1),
                  Expanded(child: _ControlList(controller: c)),
                ],
              ),
            ),
            const VerticalDivider(width: 1),
            SizedBox(width: 360, child: ControlPanel(controller: c)),
          ],
        ),
      ),
    );
  }
}

Future<void> _save(BuildContext context, CoreController c) async {
  if (!c.dirty) return;
  final messenger = ScaffoldMessenger.of(context);
  try {
    await c.save();
    messenger.showSnackBar(const SnackBar(content: Text('Saved and sent to your devices')));
  } catch (e) {
    messenger.showSnackBar(SnackBar(content: Text('Could not save: $e')));
  }
}

IconData controlIcon(ControlKind kind) => switch (kind) {
  ButtonKind(action: LaunchAction()) => Icons.launch,
  ButtonKind(action: FocusAction()) => Icons.flip_to_front,
  ButtonKind() => Icons.keyboard,
  VmGainKind() => Icons.tune,
  VmMuteKind() => Icons.volume_off,
  VmMeterKind() => Icons.graphic_eq,
  ObsSceneKind() => Icons.videocam_outlined,
  ObsRecordKind() => Icons.fiber_manual_record,
  ObsStreamKind() => Icons.sensors,
  ObsMuteKind() => Icons.mic_off,
  ObsVisibilityKind() => Icons.visibility_outlined,
  MacroKind() => Icons.playlist_play,
};

class _Toolbar extends StatelessWidget {
  const _Toolbar({required this.controller});
  final CoreController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Controls', style: text.titleMedium),
                Text('Phones add these from their widget drawer and arrange them.', style: text.bodySmall),
              ],
            ),
          ),
          if (c.dirty) ...[
            Tooltip(
              message: 'Unsaved changes',
              child: Icon(Icons.edit_note, color: Theme.of(context).colorScheme.tertiary),
            ),
            const SizedBox(width: 8),
            TextButton(onPressed: c.revert, child: const Text('Revert')),
            const SizedBox(width: 8),
          ],
          _AddMenu(controller: c),
          const SizedBox(width: 8),
          FilledButton.icon(
            onPressed: c.dirty ? () => _save(context, c) : null,
            icon: const Icon(Icons.save),
            label: const Text('Save'),
          ),
        ],
      ),
    );
  }
}

class _AddMenu extends StatelessWidget {
  const _AddMenu({required this.controller});
  final CoreController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final full = c.draft.controls.length >= maxControls;
    MenuItemButton item(String label, ControlKind kind) => MenuItemButton(
      leadingIcon: Icon(controlIcon(kind)),
      onPressed: () => c.addControl(kind),
      child: Text(label),
    );
    return MenuAnchor(
      menuChildren: [
        item('Hotkey', const ButtonKind(HotkeyAction(modifiers: [Modifier.ctrl], key: 'C'))),
        item('Program launcher', const ButtonKind(LaunchAction(program: ''))),
        item('Window switcher', const ButtonKind(FocusAction())),
        item('Macro', const MacroKind([])),
        const Divider(),
        item('Voicemeeter channel strip', const VmGainKind(VmTarget.strip(0))),
        item('Voicemeeter mute', const VmMuteKind(VmTarget.strip(0))),
        item('Voicemeeter level meter', const VmMeterKind(VmTarget.bus(0))),
        const Divider(),
        item('OBS scene', c.newSceneKind()),
        item('OBS record', const ObsRecordKind()),
        item('OBS stream', const ObsStreamKind()),
        item('OBS mute', c.newMuteKind()),
        item('OBS show/hide source', c.newVisibilityKind()),
      ],
      builder: (context, menu, _) => FilledButton.tonalIcon(
        onPressed: full ? null : () => menu.isOpen ? menu.close() : menu.open(),
        icon: const Icon(Icons.add),
        label: const Text('Add control'),
      ),
    );
  }
}

class _ControlList extends StatelessWidget {
  const _ControlList({required this.controller});
  final CoreController controller;

  @override
  Widget build(BuildContext context) {
    final controls = controller.draft.controls;
    if (controls.isEmpty) {
      return Center(
        child: Text(
          'No controls yet. Use "Add control" to create one.',
          style: TextStyle(color: Theme.of(context).colorScheme.outline),
        ),
      );
    }
    return ReorderableListView.builder(
      padding: const EdgeInsets.all(16),
      itemCount: controls.length,
      buildDefaultDragHandles: false,
      onReorderItem: controller.moveControl,
      itemBuilder: (context, i) => _ControlTile(
        key: ValueKey(controls[i].id),
        index: i,
        control: controls[i],
        audio: controller.audio,
        obs: controller.obs,
        selected: controls[i].id == controller.selectedId,
        onTap: () => controller.select(controls[i].id),
      ),
    );
  }
}

class _ControlTile extends StatelessWidget {
  const _ControlTile({
    super.key,
    required this.index,
    required this.control,
    required this.audio,
    required this.obs,
    required this.selected,
    required this.onTap,
  });
  final int index;
  final DeckControl control;
  final AudioStatus audio;
  final ObsStatus obs;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final color = Color(control.argb);
    final onColor = color.computeLuminance() > 0.5 ? Colors.black87 : Colors.white;
    final kind = control.kind;
    final channel = kind is VmKind ? audio.channel(kind.target) : null;
    final missing = kind is VmKind && audio.state == AudioState.connected && channel == null;
    final obsMissing = obs.state == ObsState.connected
        ? switch (kind) {
            ObsSceneKind(:final scene) when !obs.scenes.contains(scene) => 'OBS has no scene "$scene"',
            ObsMuteKind(:final input) when !obs.inputs.contains(input) => 'OBS has no audio source "$input"',
            ObsVisibilityKind(:final scene, :final source)
                when !(obs.sceneSources[scene]?.any((s) => s.name == source) ?? false) =>
              'OBS has no source "$source" in the scene "$scene"',
            _ => null,
          }
        : null;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Card(
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: selected ? BorderSide(color: Theme.of(context).colorScheme.primary, width: 2) : BorderSide.none,
        ),
        child: ListTile(
          onTap: onTap,
          leading: Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(10)),
            child: Icon(controlIcon(kind), color: onColor),
          ),
          title: Text(control.label.isEmpty ? '(no label)' : control.label),
          subtitle: Text(switch (kind) {
            VmKind() when channel != null => '${kind.describe()} · ${channel.display}',
            _ => kind.describe(),
          }),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (missing || obsMissing != null)
                Tooltip(
                  message: obsMissing ?? 'This ${audio.edition?.label ?? 'Voicemeeter'} has no ${(kind as VmKind).target}',
                  child: Icon(Icons.warning_amber, color: Theme.of(context).colorScheme.error),
                ),
              const SizedBox(width: 8),
              ReorderableDragStartListener(
                index: index,
                child: MouseRegion(
                  cursor: SystemMouseCursors.grab,
                  child: Icon(Icons.drag_handle, color: Theme.of(context).colorScheme.outline),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
