import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:relay_deck_desktop/ipc/core_client.dart';
import 'package:relay_deck_desktop/ui/control_panel.dart';
import 'package:relay_deck_desktop/main.dart';
import 'package:relay_deck_desktop/state/core_controller.dart';
import 'package:relay_protocol/relay_protocol.dart';

/// In-memory stand-in for the core, built from the shared IPC fixture.
class FakeCore implements CoreApi {
  FakeCore() {
    final f = jsonDecode(File('../../protocol/fixtures/ipc_messages.json').readAsStringSync()) as Map<String, dynamic>;
    state = (f['responses'] as List).first['result'] as Map<String, dynamic>;
    state['library'] = jsonDecode(File('../../protocol/fixtures/library.json').readAsStringSync());
  }

  late Map<String, dynamic> state;
  final calls = <String>[];
  final params = <String, Object?>{};
  final _events = StreamController<IpcEvent>.broadcast();
  final _done = Completer<void>();

  @override
  Future<dynamic> call(String method, [Object? params]) async {
    calls.add(method);
    this.params[method] = params;
    switch (method) {
      case IpcMethods.getState:
        return state;
      case IpcMethods.getSupportedKeys:
        return {
          'keys': [
            for (final k in ['A', 'C', 'Esc', 'VolumeMute']) {'name': k, 'group': 'Test'},
          ],
        };
      case IpcMethods.saveLibrary:
        final library = Map<String, dynamic>.of((params as Map)['library'] as Map<String, dynamic>);
        library['version'] = (state['library']['version'] as int) + 1;
        state['library'] = library;
        return {'library': library};
      case IpcMethods.listWindows:
        return {
          'windows': [
            {'title': 'Inbox - Mail', 'path': r'C:\Program Files\WindowsApps\ApplicationFrameHost.exe'},
            {'title': 'New Tab - Google Chrome', 'path': r'C:\Program Files\Google\Chrome\Application\chrome.exe'},
          ],
        };
      default:
        return null;
    }
  }

  void emit(IpcEvent e) => _events.add(e);

  @override
  Stream<IpcEvent> get events => _events.stream;
  @override
  Future<void> get done => _done.future;
  @override
  Future<void> close() async {
    if (!_done.isCompleted) _done.complete();
  }
}

/// Answers file and folder pickers without a dialog, and records what they asked for.
class FakeFileSelector extends FileSelectorPlatform with MockPlatformInterfaceMixin {
  FakeFileSelector({this.file, this.folder});
  final String? file;
  final String? folder;
  final asked = <String>[];

  @override
  Future<XFile?> openFile({List<XTypeGroup>? acceptedTypeGroups, String? initialDirectory, String? confirmButtonText}) async {
    asked.add('file: ${acceptedTypeGroups?.map((g) => g.label).join(', ')}');
    return file == null ? null : XFile(file!);
  }

  @override
  Future<String?> getDirectoryPath({String? initialDirectory, String? confirmButtonText}) async {
    asked.add('folder');
    return folder;
  }
}

void main() {
  Future<CoreController> startApp(WidgetTester tester, FakeCore core) async {
    tester.view.physicalSize = const Size(1400, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = CoreController(connect: () async => core);
    unawaited(controller.start());
    await tester.pumpWidget(ChangeNotifierProvider.value(value: controller, child: const RelayDeckApp()));
    await tester.pumpAndSettle();
    return controller;
  }

  testWidgets('lists the controls with Voicemeeter names, adds a button and saves', (tester) async {
    final core = FakeCore();
    final controller = await startApp(tester, core);

    expect(find.text('Task Manager'), findsOneWidget);
    expect(find.text('Ctrl + Shift + Esc'), findsOneWidget);
    expect(find.text('Strip 1 channel strip · Input 1 · Mic'), findsOneWidget);
    expect(find.text('Bus 3 level · A3 · Speakers'), findsOneWidget);
    expect(find.text('Desk PC · port 47130'), findsOneWidget);
    expect(find.text('Voicemeeter Banana connected'), findsOneWidget);

    await tester.tap(find.text('Add control'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hotkey'));
    await tester.pumpAndSettle();
    expect(find.text('New hotkey'), findsWidgets);
    // A hotkey's editor has no way to turn it into a program launcher.
    expect(find.text('Shortcut to press when tapped'), findsOneWidget);
    expect(find.text('Program'), findsNothing);
    expect(controller.dirty, isTrue);

    await tester.enterText(find.widgetWithText(TextField, 'Label'), 'Copy');
    await tester.pumpAndSettle();
    expect(find.text('Copy'), findsWidgets);

    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(core.calls, contains(IpcMethods.saveLibrary));
    expect(controller.dirty, isFalse);
    expect(controller.saved.version, 8);
    expect(controller.saved.controls.map((c) => c.label), contains('Copy'));

    // Devices page lists the paired phone.
    await tester.tap(find.text('Devices'));
    await tester.pumpAndSettle();
    expect(find.text('Pixel 9'), findsOneWidget);
    expect(find.textContaining('Connected'), findsOneWidget);

    controller.dispose();
  });

  testWidgets('a program launcher takes a program, arguments and a folder', (tester) async {
    final core = FakeCore();
    final controller = await startApp(tester, core);

    await tester.tap(find.text('Add control'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Program launcher'));
    await tester.pumpAndSettle();
    expect(find.text('Enter the program to run.'), findsOneWidget);

    await tester.enterText(find.widgetWithText(TextField, 'Program'), r'"C:\Tools\app.exe"');
    await tester.enterText(find.widgetWithText(TextField, 'Arguments'), '--mode "quiet run"');
    await tester.enterText(find.widgetWithText(TextField, 'Start in (optional)'), r'D:\work');
    await tester.pumpAndSettle();
    const expected = LaunchAction(program: r'"C:\Tools\app.exe"', arguments: '--mode "quiet run"', workingDir: r'D:\work');
    expect(controller.selected!.kind, isA<ButtonKind>().having((k) => k.action, 'action', expected));
    expect(find.text('Run app.exe --mode "quiet run"'), findsOneWidget);

    // A program launcher's editor has no hotkey fields.
    expect(find.text('New program'), findsWidgets);
    expect(find.byType(HotkeyEditor), findsNothing);

    await tester.tap(find.text('Test'));
    await tester.pumpAndSettle();
    expect(core.calls, contains(IpcMethods.testButton));

    // Browse fills the fields from the pickers; a cancelled picker changes nothing.
    final picker = FakeFileSelector(file: r'C:\Games\Foo\foo.exe', folder: r'C:\Games\Saves');
    FileSelectorPlatform.instance = picker;
    await tester.tap(find.text('Browse…').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Browse…').last);
    await tester.pumpAndSettle();
    expect(picker.asked, ['file: Programs, All files', 'folder']);
    expect(
      (controller.selected!.kind as ButtonKind).action,
      const LaunchAction(program: r'C:\Games\Foo\foo.exe', arguments: '--mode "quiet run"', workingDir: r'C:\Games\Saves'),
    );
    expect(find.widgetWithText(TextField, r'C:\Games\Foo\foo.exe'), findsOneWidget);
    FileSelectorPlatform.instance = FakeFileSelector();
    await tester.tap(find.text('Browse…').first);
    await tester.pumpAndSettle();
    expect((controller.selected!.kind as ButtonKind).action, isA<LaunchAction>().having((a) => a.program, 'program', r'C:\Games\Foo\foo.exe'));
    controller.dispose();
  });

  testWidgets('a window switcher picks an open window or matches by program and title', (tester) async {
    final core = FakeCore();
    final controller = await startApp(tester, core);
    FocusAction action() => (controller.selected!.kind as ButtonKind).action as FocusAction;

    await tester.tap(find.text('Add control'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Window switcher'));
    await tester.pumpAndSettle();
    expect(find.text('Enter a program, a title, or both.'), findsOneWidget);
    expect(controller.selected!.label, 'New window');

    // Picking a window takes its program; the label follows while it is the default.
    await tester.tap(find.text('Pick an open window…'));
    await tester.pumpAndSettle();
    expect(core.calls, contains(IpcMethods.listWindows));
    await tester.enterText(find.widgetWithText(TextField, 'Filter'), 'chrome');
    await tester.pumpAndSettle();
    expect(find.text('Inbox - Mail'), findsNothing);
    await tester.tap(find.text('New Tab - Google Chrome'));
    await tester.pumpAndSettle();
    expect(action(), const FocusAction(program: 'chrome.exe'));
    expect(controller.selected!.label, 'chrome');
    expect(find.text('Bring chrome.exe to the front'), findsOneWidget);

    // A store app is told apart by its title.
    await tester.tap(find.text('Pick an open window…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Inbox - Mail'));
    await tester.pumpAndSettle();
    expect(action(), const FocusAction(title: 'Inbox - Mail'));

    await tester.enterText(find.widgetWithText(TextField, 'Program'), 'olk');
    await tester.pumpAndSettle();
    expect(action(), const FocusAction(program: 'olk', title: 'Inbox - Mail'));

    await tester.tap(find.text('Test'));
    await tester.pumpAndSettle();
    expect(core.calls, contains(IpcMethods.testButton));
    controller.dispose();
  });

  testWidgets('a macro adds, edits, reorders and removes steps, then tests them', (tester) async {
    final core = FakeCore();
    final controller = await startApp(tester, core);
    List<MacroStep> steps() => (controller.selected!.kind as MacroKind).steps;
    Finder test() => find.widgetWithText(OutlinedButton, 'Test');
    Future<void> addStep(String label) async {
      await tester.tap(find.text('Add step'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }

    expect(find.text('Switch OBS to "BRB", then 7 more'), findsOneWidget);

    await tester.tap(find.text('Add control'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Macro'));
    await tester.pumpAndSettle();
    expect(controller.selected!.label, 'New macro');
    expect(find.text('No steps yet. Add the first one below.'), findsOneWidget);
    expect(tester.widget<OutlinedButton>(test()).onPressed, isNull);

    // A new step opens for editing.
    await addStep('Wait');
    expect(steps(), [const DelayStep(500)]);
    await tester.enterText(find.widgetWithText(TextField, 'Wait'), '1.5');
    await tester.pumpAndSettle();
    expect(steps(), [const DelayStep(1500)]);
    expect(find.text('Wait 1.5 s'), findsNWidgets(2), reason: 'on the step and as the control\'s description');
    await tester.enterText(find.widgetWithText(TextField, 'Wait'), '61');
    await tester.pumpAndSettle();
    expect(find.text('Enter 0 to 60 seconds.'), findsOneWidget);
    expect(steps(), [const DelayStep(1500)]);

    await addStep('OBS: record');
    expect(find.text('Start recording'), findsOneWidget);
    await tester.tap(find.text('Stop'));
    await tester.pumpAndSettle();
    expect(steps(), [const DelayStep(1500), const ObsRecordStep(SwitchMode.off)]);

    // Moving a step up swaps it with the one before.
    await tester.tap(find.byTooltip('Move up').at(1));
    await tester.pumpAndSettle();
    expect(steps(), [const ObsRecordStep(SwitchMode.off), const DelayStep(1500)]);

    await addStep('Run a program');
    expect(tester.widget<OutlinedButton>(test()).onPressed, isNull, reason: 'the program is still empty');
    await tester.tap(find.byTooltip('Remove step').last);
    await tester.pumpAndSettle();
    expect(steps(), hasLength(2));

    await tester.tap(test());
    await tester.pumpAndSettle();
    expect(core.calls, contains(IpcMethods.testMacro));
    expect(core.params[IpcMethods.testMacro], {
      'steps': [
        {'type': 'obsRecord', 'mode': 'off'},
        {'type': 'delay', 'ms': 1500},
      ],
    });

    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(controller.saved.controls.last.kind, isA<MacroKind>());
    controller.dispose();
  });

  testWidgets('a new channel strip follows the strip or bus picked for it', (tester) async {
    final core = FakeCore();
    final controller = await startApp(tester, core);

    await tester.tap(find.text('Add control'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Voicemeeter channel strip'));
    await tester.pumpAndSettle();
    expect(controller.selected!.label, 'Mic', reason: 'named after Strip 1 as labeled in Voicemeeter');
    expect(find.text('Show level meter'), findsOneWidget);

    await tester.tap(find.text('Output bus'));
    await tester.pumpAndSettle();
    expect(controller.selected!.label, 'A1');

    await tester.tap(find.widgetWithText(DropdownButtonFormField<int>, 'A1'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('A3 · Speakers').last);
    await tester.pumpAndSettle();
    final fader = controller.selected!;
    expect(fader.label, 'Speakers');
    expect(fader.kind, isA<VmGainKind>().having((k) => k.target, 'target', const VmTarget.bus(2)));

    // A label the user typed is kept when the target changes.
    await tester.enterText(find.widgetWithText(TextField, 'Label'), 'Room');
    await tester.pump();
    await tester.tap(find.text('Input strip'));
    await tester.pumpAndSettle();
    expect(controller.selected!.label, 'Room');

    await tester.tap(find.text('Show level meter'));
    await tester.pumpAndSettle();
    expect((controller.selected!.kind as VmGainKind).meter, isFalse);
    controller.dispose();
  });

  testWidgets('OBS controls pick from what OBS reports', (tester) async {
    final core = FakeCore();
    final controller = await startApp(tester, core);

    await tester.tap(find.text('Add control'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OBS scene'));
    await tester.pumpAndSettle();
    expect(controller.selected!.label, 'Starting soon', reason: 'the top scene in OBS');

    await tester.tap(find.widgetWithText(DropdownButtonFormField<String>, 'Starting soon'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('BRB').last);
    await tester.pumpAndSettle();
    expect(controller.selected!.kind, isA<ObsSceneKind>().having((k) => k.scene, 'scene', 'BRB'));
    expect(controller.selected!.label, 'BRB', reason: 'the default label follows the scene');

    // A control naming a scene OBS does not have is flagged.
    expect(find.byTooltip('OBS has no scene "Gameplay"'), findsNothing);
    controller.updateControl(controller.selected!.copyWith(kind: const ObsSceneKind('Old scene')));
    await tester.pumpAndSettle();
    expect(find.byTooltip('OBS has no scene "Old scene"'), findsOneWidget);
    expect(find.text('Old scene (not in OBS)'), findsOneWidget);

    await tester.tap(find.text('Add control'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OBS mute'));
    await tester.pumpAndSettle();
    expect(controller.selected!.kind, isA<ObsMuteKind>().having((k) => k.input, 'input', 'Desktop Audio'));
    controller.dispose();
  });

  testWidgets('a show/hide control picks a scene, then one of its sources or groups', (tester) async {
    final core = FakeCore();
    final controller = await startApp(tester, core);
    ObsVisibilityKind kind() => controller.selected!.kind as ObsVisibilityKind;

    await tester.tap(find.text('Add control'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OBS show/hide source'));
    await tester.pumpAndSettle();
    expect((kind().scene, kind().source), ('Gameplay', 'Webcam'), reason: 'Starting soon has no sources');
    expect(controller.selected!.label, 'Webcam');

    await tester.tap(find.widgetWithText(DropdownButtonFormField<String>, 'Webcam'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Alerts (group)').last);
    await tester.pumpAndSettle();
    expect(kind().source, 'Alerts');

    // A scene without that source switches to its top source.
    await tester.tap(find.widgetWithText(DropdownButtonFormField<String>, 'Gameplay'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('BRB').last);
    await tester.pumpAndSettle();
    expect((kind().scene, kind().source), ('BRB', 'BRB card'));
    expect(controller.selected!.label, 'BRB card');
    controller.dispose();
  });

  testWidgets('the OBS page saves connection settings', (tester) async {
    final core = FakeCore();
    final controller = await startApp(tester, core);

    await tester.tap(find.text('OBS'));
    await tester.pumpAndSettle();
    expect(find.text('Connected to OBS'), findsOneWidget);
    expect(find.text('3 scenes · 2 audio sources'), findsOneWidget);

    await tester.enterText(find.widgetWithText(TextField, 'Port'), '4456');
    await tester.enterText(find.widgetWithText(TextField, 'Password'), 'hunter2');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();
    expect(core.params[IpcMethods.setObsSettings], {
      'enabled': true,
      'host': '127.0.0.1',
      'port': 4456,
      'password': 'hunter2',
    });

    // The core reports the outcome as an event.
    core.emit(
      IpcEvent(IpcEvents.obsChanged, {
        'state': 'authFailed',
        'enabled': true,
        'host': '127.0.0.1',
        'port': 4456,
        'hasPassword': true,
        'error': 'OBS refused the password',
        'scenes': [],
        'inputs': [],
      }),
    );
    await tester.pumpAndSettle();
    expect(find.text('OBS refused the password'), findsOneWidget);
    expect(controller.obs.port, 4456);
    controller.dispose();
  });

  test('reorders and deletes controls; labels without Voicemeeter', () async {
    final core = FakeCore();
    core.state['audio'] = {'state': 'notRunning', 'strips': [], 'buses': []};
    final controller = CoreController(connect: () async => core);
    unawaited(controller.start());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final ids = [for (final c in controller.draft.controls) c.id];
    controller.moveControl(0, 2);
    expect([for (final c in controller.draft.controls) c.id], [ids[1], ids[2], ids[0], ...ids.skip(3)]);
    controller.deleteControl(ids[1]);
    expect(controller.draft.controls, hasLength(ids.length - 1));
    expect(controller.defaultLabel(const VmMuteKind(VmTarget.strip(4))), 'Strip 5 mute');
    controller.revert();
    expect(controller.dirty, isFalse);
    controller.dispose();
  });

  test('finds the core build output in the repo', () {
    // Only meaningful after `cargo build`; the lookup must not throw either way.
    CoreClient.findCoreExecutable();
  });
}
