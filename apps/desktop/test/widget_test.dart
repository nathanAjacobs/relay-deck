import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:relay_deck_desktop/ipc/core_client.dart';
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
  final _events = StreamController<IpcEvent>.broadcast();
  final _done = Completer<void>();

  @override
  Future<dynamic> call(String method, [Object? params]) async {
    calls.add(method);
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
      default:
        return null;
    }
  }

  @override
  Stream<IpcEvent> get events => _events.stream;
  @override
  Future<void> get done => _done.future;
  @override
  Future<void> close() async {
    if (!_done.isCompleted) _done.complete();
  }
}

void main() {
  Future<CoreController> startApp(WidgetTester tester, FakeCore core) async {
    tester.view.physicalSize = const Size(1400, 900);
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
    await tester.tap(find.text('Button'));
    await tester.pumpAndSettle();
    expect(find.text('New button'), findsWidgets);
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

  test('reorders and deletes controls; labels without Voicemeeter', () async {
    final core = FakeCore();
    core.state['audio'] = {'state': 'notRunning', 'strips': [], 'buses': []};
    final controller = CoreController(connect: () async => core);
    unawaited(controller.start());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final ids = [for (final c in controller.draft.controls) c.id];
    controller.moveControl(0, 2);
    expect([for (final c in controller.draft.controls) c.id], [ids[1], ids[2], ids[0], ids[3]]);
    controller.deleteControl(ids[1]);
    expect(controller.draft.controls, hasLength(3));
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
