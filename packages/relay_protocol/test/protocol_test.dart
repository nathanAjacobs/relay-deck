import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:relay_protocol/relay_protocol.dart';
import 'package:test/test.dart';

dynamic fixture(String name) => jsonDecode(File('../../protocol/fixtures/$name').readAsStringSync());

const deep = DeepCollectionEquality();

void main() {
  group('fixtures round-trip', () {
    test('library', () {
      final json = fixture('library.json') as Map<String, dynamic>;
      final library = ControlLibrary.fromJson(json);
      expect(deep.equals(library.toJson(), json), isTrue);
      expect(library.controls.first.kind.describe(), 'Ctrl + Shift + Esc');
      expect([for (final c in library.controls) c.kind.describe()].skip(1), [
        r'Run notepad.exe "C:\Users\Public\to do.txt"',
        'Strip 1 channel strip',
        'Strip 1 mute',
        'Bus 3 level',
        'OBS scene "Gameplay"',
        'OBS recording',
        'OBS streaming',
        'OBS mute "Desktop Audio"',
        'OBS show/hide "Webcam" in "Gameplay"',
        'Switch OBS to "BRB", then 7 more',
      ]);
      expect([for (final c in library.controls) c.hasMeter], [false, false, true, false, true, false, false, false, false, false, false]);
      final launch = (library.controls[1].kind as ButtonKind).action as LaunchAction;
      expect(launch.programName, 'notepad.exe');
      expect(const LaunchAction(program: 'https://example.com/a').programName, 'https://example.com/a');
      expect(ButtonAction.fromJson({'type': 'launch', 'program': 'notepad'}), const LaunchAction(program: 'notepad'));
      expect(ButtonAction.fromJson({'type': 'focus', 'title': 'Spotify'}), const FocusAction(title: 'Spotify'));
      expect(const FocusAction(program: r'"C:\Apps\obs64.exe"', title: 'OBS').describe(), 'Bring "OBS" (obs64.exe) to the front');
      expect(const FocusAction().isComplete, isFalse);
      const focus = FocusAction(program: 'Discord.exe');
      expect(focus.describe(), 'Bring Discord.exe to the front');
      expect(ButtonAction.fromJson(focus.toJson()), focus);
      expect(const WindowInfo(title: 'x', path: r'C:\Apps\obs64.exe').programName, 'obs64.exe');
      expect([for (final c in library.controls) c.kind is ObsKind].where((o) => o), hasLength(5));

      final macro = library.controls.last.kind as MacroKind;
      expect([for (final s in macro.steps) s.describe()], [
        'Switch OBS to "BRB"',
        'Mute OBS "Mic/Aux"',
        'Mute/unmute Strip 1',
        'Wait 500 ms',
        'Ctrl + M',
        'Hide "Timer" in "BRB"',
        'Stop recording',
        'Start or stop streaming',
      ]);
      expect(macro.isComplete, isTrue);
      expect(macro.hasHotkey, isTrue);
      expect(MacroStep.fromJson(macro.steps[1].toJson()), macro.steps[1]);
      expect(macro.steps[1] == const ObsMuteStep('Mic/Aux'), isFalse);
      expect(const MacroKind([]).isComplete, isFalse);
      expect(const MacroKind([ActionStep(LaunchAction(program: ' '))]).isComplete, isFalse);
      expect(DelayStep.formatDelay(1500), '1.5 s');
      expect(DelayStep.formatDelay(2000), '2 s');
    });

    test('arrangement', () {
      final json = fixture('arrangement.json') as Map<String, dynamic>;
      final a = Arrangement.fromJson(json);
      expect(deep.equals(a.toJson(), json), isTrue);
      expect(a.pageOf('aaaaaaaa-0000-4000-8000-000000000004'), 1);
      final opener = a.pages[1].widgets.last;
      expect((opener.controlId, opener.folderId), (null, 'ffffffff-0000-4000-8000-000000000001'));
      final stream = a.folder(opener.folderId!)!;
      expect((stream.name, stream.widgetCount), ('Stream', 2));
      expect(a.view(stream.id).pages, same(stream.pages));
    });

    test('net messages', () {
      for (final m in fixture('net_messages.json') as List) {
        final msg = NetMessage.fromJson(m as Map<String, dynamic>);
        expect(msg.type, m['type']);
        expect(deep.equals(msg.toJson(), m), isTrue, reason: '${msg.toJson()} != $m');
      }
    });

    test('protocol version matches the core', () {
      // The core's own fixture test checks this same value, so a bump on one
      // side only fails here instead of at pairing time.
      final hello = (fixture('net_messages.json') as List).firstWhere((m) => m['type'] == 'serverHello');
      expect(protocolVersion, hello['protocolVersion']);
    });

    test('ipc state snapshot', () {
      final f = fixture('ipc_messages.json') as Map<String, dynamic>;
      final result = (f['responses'] as List).first['result'] as Map<String, dynamic>;
      final snap = StateSnapshot.fromJson(result);
      expect(deep.equals(snap.toJson(), result), isTrue);
      expect(snap.devices.single.connected, isTrue);
      expect(snap.audio.edition, VmEdition.banana);
      expect(snap.audio.channel(const VmTarget.bus(2))?.display, 'A3 · Speakers');
      expect(snap.audio.channel(const VmTarget.bus(5)), isNull);
      final events = f['events'] as List;
      expect(snap.obs.state, ObsState.connected);
      expect(snap.obs.scenes, ['Starting soon', 'Gameplay', 'BRB']);
      expect([for (final s in snap.obs.sceneSources['Gameplay']!) if (s.group) s.name], ['Alerts']);
      final audio = AudioStatus.fromJson((events[2] as Map)['data'] as Map<String, dynamic>);
      expect(audio.state, AudioState.notRunning);
      final obsJson = (events[3] as Map)['data'] as Map<String, dynamic>;
      final obs = ObsStatus.fromJson(obsJson);
      expect(obs.state, ObsState.authFailed);
      expect(obs.error, 'OBS needs a password');
      expect(deep.equals(obs.toJson(), obsJson), isTrue);
      expect(StateSnapshot.fromJson({...result}..remove('obs')).obs.state, ObsState.disabled);
    });
  });

  group('arrangement editing', () {
    DeckControl control(ControlKind kind) => DeckControl(id: newUuid(), label: 'x', color: '#000000', kind: kind);
    const button = ButtonKind(HotkeyAction(key: 'A'));
    const fader = VmGainKind(VmTarget.strip(0));

    test('place fills pages row by row and adds a page when full', () {
      var a = const Arrangement(version: 1, cols: 2, rows: 3, pages: [ArrangementPage()]);
      for (var i = 0; i < 4; i++) {
        a = a.place(control(button))!.$1;
      }
      expect([for (final w in a.pages[0].widgets) (w.col, w.row)], [(0, 0), (1, 0), (0, 1), (1, 1)]);
      final (withFader, page) = a.place(control(fader))!;
      expect(page, 1, reason: 'a 1x3 fader no longer fits on page 1');
      expect(withFader.pages[1].widgets.single.height, 3);
    });

    test('update refuses overlaps and moves between pages', () {
      var a = const Arrangement(version: 1, cols: 3, rows: 3, pages: [ArrangementPage(), ArrangementPage()]);
      a = a.place(control(button))!.$1;
      a = a.place(control(fader))!.$1;
      final first = a.pages[0].widgets[0];
      final tall = a.pages[0].widgets[1];
      expect((tall.col, tall.row), (1, 0));
      expect(a.update(first.copyWith(width: 2)), isNull, reason: 'would cover the fader');
      expect(a.update(first.copyWith(col: 3)), isNull, reason: 'outside the grid');
      final moved = a.update(first.copyWith(col: 2, row: 2), toPage: 1)!;
      expect(moved.pages[0].widgets.map((w) => w.id), [tall.id]);
      expect(moved.pageOf(first.id), 1);
      expect(moved.remove(first.id).pageOf(first.id), -1);
    });

    test('resized keeps what fits and re-places the rest', () {
      var a = const Arrangement(version: 1, cols: 4, rows: 4, pages: [ArrangementPage()]);
      a = a.place(control(fader))!.$1;
      final b = a.pages[0].widgets.single.copyWith(col: 2, row: 0);
      a = a.update(b)!;
      final small = a.resized(2, 2);
      final w = small.pages[0].widgets.single;
      expect((small.cols, small.rows), (2, 2));
      expect((w.col, w.row, w.width, w.height), (0, 0, 2, 2));
      expect(a.resized(1, 99).cols, minCols);
    });

    test('pages and pruning', () {
      final c = control(button);
      var a = const Arrangement(version: 1, cols: 2, rows: 2, pages: [ArrangementPage()]).place(c)!.$1;
      expect(a.removePage(0), isNull, reason: 'keeps one page');
      a = a.addPage()!;
      expect(a.removePage(0)!.pages.single.widgets, isEmpty);
      expect(a.retainControls({}).pages[0].widgets, isEmpty);
      expect(a.retainControls({c.id}).pages[0].widgets, hasLength(1));
    });

    test('folders hold widgets, nest, move and vanish with their widget', () {
      final c = control(button);
      var a = const Arrangement(version: 1, cols: 3, rows: 3, pages: [ArrangementPage()]).place(c)!.$1;
      final (withTools, page, tools) = a.addFolder(name: 'Tools', color: '#F59E0B')!;
      a = withTools;
      expect(page, 0);
      final toolsWidget = a.pages[0].widgets.last;
      expect(toolsWidget.folderId, tools);
      expect(a.folder(tools)!.pages, hasLength(1));

      // A control added inside the folder lands on its pages only.
      final inside = a.view(tools).place(control(button))!;
      a = a.withPages(tools, inside.$1.pages);
      expect(a.pages[0].widgets, hasLength(2));
      expect(a.folder(tools)!.widgetCount, 1);

      // Nested: a folder in the folder.
      final (nested, _, sub) = a.addFolder(name: 'Sub', color: '#000000', inFolder: tools)!;
      a = nested;
      expect(a.folders.map((f) => f.name), ['Tools', 'Sub']);

      // Moving the deck's button into Sub, then back out.
      final buttonWidget = a.pages[0].widgets.first;
      final (inSub, _) = a.moveWidget(buttonWidget, toFolder: sub)!;
      expect(inSub.pages[0].widgets.map((w) => w.id), [toolsWidget.id]);
      expect(inSub.folder(sub)!.widgetCount, 1);
      final (back, _) = inSub.moveWidget(buttonWidget, fromFolder: sub)!;
      expect(back.pages[0].widgets.map((w) => w.id), contains(buttonWidget.id));

      // A folder cannot go into itself or a folder inside it.
      expect(a.canMoveInto(toolsWidget, sub), isFalse);
      expect(a.moveWidget(toolsWidget, toFolder: tools), isNull);
      expect(a.canMoveInto(toolsWidget, null), isTrue);

      // Removing a folder's widget drops it and everything inside.
      final gone = a.withPages(null, a.remove(toolsWidget.id).pages);
      expect(gone.folders, isEmpty);

      // Deleted controls leave folders too; resizing reaches folder pages.
      expect(a.retainControls({c.id}).folder(tools)!.widgetCount, 1, reason: 'only Sub is left');
      final resized = a.resized(2, 2);
      expect(resized.folders, hasLength(2));
      expect(Arrangement.fromJson(a.toJson()).toJson(), a.toJson());
    });
  });

  test('crypto matches the Rust vectors', () {
    final v = fixture('crypto_vectors.json') as Map<String, dynamic>;
    final code = v['code'] as String;
    final tp = v['thumbprint'] as String;
    final cn = List.filled(32, 1);
    final sn = List.filled(32, 2);
    expect(pairingId(code), v['pairingId']);
    expect(base64.encode(pairingProof(code, ProofRole.server, tp, cn, sn)), v['serverProof']);
    expect(base64.encode(pairingProof(code, ProofRole.client, tp, cn, sn)), v['clientProof']);
    expect(base64.encode(authMac(List.filled(32, 3), tp, sn, 'device-1')), v['authMac']);
    final proof = pairingProof(code, ProofRole.server, tp, cn, sn);
    expect(verifyPairingProof(code, ProofRole.server, tp.toLowerCase(), cn, sn, proof), isTrue);
    expect(verifyPairingProof(code, ProofRole.client, tp, cn, sn, proof), isFalse);
  });

  test('uuids', () {
    final id = newUuid();
    expect(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$').hasMatch(id), isTrue);
    expect(newUuid(), isNot(id));
  });

  test('pairing codes', () {
    expect(normalizePairingCode(' abcd-efgh-jkmn-pqrs '), 'ABCDEFGHJKMNPQRS');
    expect(normalizePairingCode('ABCD-EFGH-JKMN-PQR0'), isNull);
    expect(formatPairingCode('ABCDEFGHJKMNPQRS'), 'ABCD-EFGH-JKMN-PQRS');
  });

  test('pair uri', () {
    final tp = 'AB' * 32;
    final p = PairUri.tryParse('relaydeck://pair?v=1&h=192.168.1.2,10.0.0.5&p=47130&fp=$tp&c=ABCD-EFGH-JKMN-PQRS&n=My%20PC')!;
    expect(p.hosts, ['192.168.1.2', '10.0.0.5']);
    expect(p.port, 47130);
    expect(p.code, 'ABCDEFGHJKMNPQRS');
    expect(p.name, 'My PC');
    expect(PairUri.tryParse('https://example.com'), isNull);
    expect(PairUri.tryParse('relaydeck://pair?v=1&h=1.2.3.4&p=1&fp=xyz&c=ABCD-EFGH-JKMN-PQRS'), isNull);
  });

  test('framing splits and joins chunks', () async {
    final a = encodeFrame({'type': 'ping'});
    final b = encodeFrame({'type': 'hello', 'libraryVersion': 3});
    final all = Uint8List.fromList([...a, ...b]);
    final chunks = [all.sublist(0, 3), all.sublist(3, a.length + 2), all.sublist(a.length + 2)];
    final out = await const FrameDecoder(maxFrame: maxNetFrame).bind(Stream.fromIterable(chunks)).toList();
    expect(out, [
      {'type': 'ping'},
      {'type': 'hello', 'libraryVersion': 3},
    ]);
    final le = encodeFrame({'x': 1}, endian: Endian.little);
    expect(le.sublist(0, 4), [7, 0, 0, 0]);
  });
}
