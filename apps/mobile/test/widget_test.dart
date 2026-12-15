import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:relay_deck_mobile/main.dart';
import 'package:relay_deck_mobile/services/deck_client.dart';
import 'package:relay_deck_mobile/services/discovery.dart';
import 'package:relay_deck_mobile/services/settings.dart';
import 'package:relay_deck_mobile/services/store.dart';
import 'package:relay_deck_mobile/ui/control_tiles.dart';
import 'package:relay_deck_mobile/ui/deck_grid.dart';
import 'package:relay_deck_mobile/ui/deck_screen.dart';
import 'package:relay_protocol/client.dart';
import 'package:relay_protocol/relay_protocol.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, dynamic> fixture(String name) =>
    jsonDecode(File('../../protocol/fixtures/$name').readAsStringSync()) as Map<String, dynamic>;

ControlLibrary fixtureLibrary() => ControlLibrary.fromJson(fixture('library.json'));
Arrangement fixtureArrangement() => Arrangement.fromJson(fixture('arrangement.json'));

// Control ids in the fixtures.
const taskManager = '6f1c2a3e-1b2c-4d5e-8f90-112233445566';
const micGain = '0a9b8c7d-6e5f-4a3b-9c2d-1e0f9a8b7c6d';
const micMute = '1b2c3d4e-5f60-4718-8293-a4b5c6d7e8f9';

/// A hardware input strip on Voicemeeter Banana, routed to A1.
const bananaStrip = {
  'gain': -6.0, 'mute': 0.0, 'solo': 0.0, 'mono': 0.0, //
  'A1': 1.0, 'A2': 0.0, 'A3': 0.0, 'B1': 0.0, 'B2': 0.0,
};

class MemoryStore implements DeckStore {
  PairedServer? server;
  ControlLibrary? library;
  Arrangement? arrangement;
  @override
  Future<PairedServer?> loadServer() async => server;
  @override
  Future<void> saveServer(PairedServer s) async => server = s;
  @override
  Future<void> clear() async {
    server = null;
    library = null;
    arrangement = null;
  }

  @override
  Future<ControlLibrary?> loadLibrary() async => library;
  @override
  Future<void> saveLibrary(ControlLibrary l) async => library = l;
  @override
  Future<Arrangement?> loadArrangement() async => arrangement;
  @override
  Future<void> saveArrangement(Arrangement a) async => arrangement = a;
}

/// A scripted PC: records what the phone sends and answers like the core.
class FakeConnection implements DeckConnection {
  FakeConnection({this.answer = true});

  /// Answer presses and saves the way the core does.
  final bool answer;
  final _in = StreamController<NetMessage>();
  late final _it = StreamIterator(_in.stream);
  final sent = <NetMessage>[];
  var _arrangementVersion = 3;

  void push(NetMessage m) => _in.add(m);

  List<T> sentOf<T extends NetMessage>() => sent.whereType<T>().toList();

  @override
  String get host => '192.0.2.1';
  @override
  String get serverName => 'Desk PC';

  @override
  void send(NetMessage m) {
    sent.add(m);
    if (!answer) return;
    switch (m) {
      case Hello():
        push(LibraryMessage(library: fixtureLibrary()));
        push(ArrangementMessage(arrangement: fixtureArrangement()));
        push(
          const ControlState(
            available: true,
            values: {micGain: bananaStrip, micMute: {'mute': 0.0}},
          ),
        );
      case Press(:final controlId):
        push(PressResult(controlId: controlId, ok: true));
      case SaveArrangement(:final arrangement):
        push(const SaveArrangementResult(ok: true));
        push(ArrangementMessage(arrangement: arrangement.copyWith(version: ++_arrangementVersion)));
      default:
        break;
    }
  }

  // No timeout here: the fake never stalls, and a timer would outlive the test.
  @override
  Future<NetMessage?> next({Duration? timeout}) async => await _it.moveNext() ? _it.current : null;

  @override
  Future<void> close() async {
    if (!_in.isClosed) await _in.close();
  }
}

const paired = PairedServer(
  serverId: '11111111-2222-4333-8444-555555555555',
  serverName: 'Desk PC',
  thumbprint: 'AB',
  deviceId: 'dev',
  deviceSecret: 'AAAA',
  hosts: ['192.0.2.1'],
  port: 47130,
);

/// Discovery that finds nothing (no platform channels in unit tests).
class _NoDiscovery extends PcDiscovery {
  @override
  Future<void> acquire() async {}
  @override
  Future<void> release() async {}
}

/// The deck screen on a phone-sized view, connected to [conn].
Future<DeckClient> pumpDeck(WidgetTester tester, FakeConnection conn, {DisplaySettings? settings}) async {
  tester.view.physicalSize = const Size(420, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  SharedPreferences.setMockInitialValues({});
  final client = DeckClient(
    store: MemoryStore()..server = paired,
    discovery: _NoDiscovery(),
    openSession: (s, {hosts}) async => conn,
  );
  await client.init();
  await tester.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: client),
        ChangeNotifierProvider.value(value: settings ?? DisplaySettings()),
      ],
      child: const MaterialApp(home: DeckScreen()),
    ),
  );
  await tester.pump();
  await tester.pump();
  return client;
}

/// Closes the session so no timer outlives the test.
Future<void> closeDeck(WidgetTester tester, DeckClient client) async {
  client.dispose();
  await tester.pump(const Duration(seconds: 1));
}

void main() {
  testWidgets('syncs, shows the first page and runs buttons', (tester) async {
    final conn = FakeConnection();
    final client = await pumpDeck(tester, conn);

    expect(conn.sent.first, isA<Hello>().having((h) => h.libraryVersion, 'library', 0));
    expect(client.status, DeckStatus.online);
    expect(client.arrangement!.version, 3);
    expect(find.text('Task Manager'), findsOneWidget);
    expect(find.text('Mic'), findsOneWidget);
    expect(find.text('Speakers'), findsNothing, reason: 'it is on page 2');
    expect(faderValue(tester), '-6.0 dB');

    // Only the meter on screen is watched.
    expect(conn.sentOf<WatchMeters>().last.controlIds, [micGain]);

    await tester.tap(find.text('Task Manager'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(conn.sentOf<Press>().single.controlId, taskManager);

    // Swiping to page 2 shows the meter and watches nothing with a fader.
    await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('Speakers'), findsOneWidget);
    expect(conn.sentOf<WatchMeters>().last.controlIds, ['2c3d4e5f-6071-4829-93a4-b5c6d7e8f9a0']);
    await closeDeck(tester, client);
  });

  testWidgets('the mute toggle shows the live state and flips it', (tester) async {
    final conn = FakeConnection();
    final client = await pumpDeck(tester, conn);
    expect(muteIcon('On'), findsOneWidget);

    conn.push(const ControlState(available: true, values: {micMute: {'mute': 1.0}}));
    await tester.pump(); // delivers the message
    await tester.pump(); // rebuilds the tile
    expect(muteIcon('Muted'), findsOneWidget);

    await tester.tap(find.text('Mic mute'));
    await tester.pump();
    expect(conn.sentOf<Press>().single.controlId, micMute);

    // Voicemeeter closes: the controls are disabled.
    conn.push(const ControlState(available: false, values: {}));
    await tester.pump();
    expect(client.live.available.value, isFalse);
    await tester.tap(find.text('Mic mute'));
    await tester.pump();
    expect(conn.sentOf<Press>(), hasLength(1));
    await closeDeck(tester, client);
  });

  testWidgets('a fader drag sends throttled values and ignores its own echo while held', (tester) async {
    final conn = FakeConnection();
    final client = await pumpDeck(tester, conn);

    final gesture = await tester.startGesture(tester.getCenter(find.byType(FaderTile)));
    for (var i = 0; i < 10; i++) {
      await gesture.moveBy(const Offset(0, -12));
      await tester.pump(const Duration(milliseconds: 8));
    }
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 50));

    final sets = conn.sentOf<SetValue>();
    expect(sets, isNotEmpty);
    expect(sets.length, lessThan(10), reason: 'moves within 40 ms are coalesced');
    final last = sets.last.value;
    expect(last, greaterThan(-6));
    expect(faderValue(tester), formatDb(last));

    // A late echo of an older position does not move the fader while it is held...
    conn.push(const ControlState(available: true, values: {micGain: {'gain': -5.0}}));
    await tester.pump(const Duration(milliseconds: 100));
    expect(faderValue(tester), formatDb(last));

    // ...but after the hold, the PC's value wins (a change made in Voicemeeter).
    await tester.pump(FaderTile.echoHold);
    expect(faderValue(tester), '-5.0 dB');

    // Double-tap resets to 0 dB.
    await tester.tap(find.byType(FaderTile));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.byType(FaderTile));
    await tester.pump(const Duration(milliseconds: 100));
    expect(conn.sentOf<SetValue>().last.value, 0);
    await tester.pump(FaderTile.echoHold);
    await closeDeck(tester, client);
  });

  testWidgets('OBS toggles light up while active and need OBS connected', (tester) async {
    const scene = '3d4e5f60-7182-4930-a4b5-c6d7e8f9a0b1';
    const record = '4e5f6071-8293-4a41-b5c6-d7e8f9a0b1c2';
    const webcam = '718293a4-b5c6-4d74-a8f9-a0b1c2d3e4f5';
    final conn = FakeConnection();
    final client = await pumpDeck(tester, conn);
    PlacedWidget at(String id, int col) => PlacedWidget(id: newUuid(), controlId: id, col: col, row: 0, width: 1, height: 1);
    conn.push(
      ArrangementMessage(
        arrangement: Arrangement(
          version: 9,
          cols: 4,
          rows: 6,
          pages: [ArrangementPage(widgets: [at(scene, 0), at(record, 1), at(webcam, 2)])],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Gameplay'), findsOneWidget);

    // Voicemeeter is up but OBS is not: OBS tiles stay disabled.
    await tester.tap(find.text('Record'));
    await tester.pump();
    expect(conn.sentOf<Press>(), isEmpty);

    conn.push(const ControlState(available: true, obsAvailable: true, values: {scene: {'active': 1.0}, record: {'active': 0.0}}));
    await tester.pump();
    await tester.pump();
    expect(muteIcon('On program'), findsOneWidget);
    expect(muteIcon('Not recording'), findsOneWidget);
    expect(find.text('Webcam'), findsOneWidget);

    conn.push(const ControlState(available: true, obsAvailable: true, values: {webcam: {'visible': 0.0}}));
    await tester.pump();
    await tester.pump();
    expect(muteIcon('Hidden'), findsOneWidget);
    await tester.tap(find.text('Webcam'));
    await tester.pump();
    expect(conn.sentOf<Press>().single.controlId, webcam);

    await tester.tap(find.text('Record'));
    await tester.pump();
    expect(conn.sentOf<Press>().last.controlId, record);
    conn.push(const ControlState(available: true, obsAvailable: true, values: {record: {'active': 1.0}}));
    await tester.pump();
    await tester.pump();
    expect(muteIcon('Recording'), findsOneWidget);

    // OBS closes.
    conn.push(const ControlState(available: true, obsAvailable: false, values: {}));
    await tester.pump();
    expect(client.live.obsAvailable.value, isFalse);
    expect(client.live.available.value, isTrue);
    await closeDeck(tester, client);
  });

  testWidgets('a macro runs on tap and shows while it runs', (tester) async {
    const macro = '8293a4b5-c6d7-4e85-b9a0-b1c2d3e4f5a7';
    final conn = FakeConnection();
    final client = await pumpDeck(tester, conn);
    conn.push(
      ArrangementMessage(
        arrangement: Arrangement(
          version: 9,
          cols: 4,
          rows: 6,
          pages: [
            ArrangementPage(widgets: [PlacedWidget(id: newUuid(), controlId: macro, col: 0, row: 0, width: 1, height: 1)]),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    final spinner = find.byType(CircularProgressIndicator);
    expect(find.text('Be right back'), findsOneWidget);
    expect(spinner, findsNothing);

    // OBS being off does not disable it: its steps may not need OBS.
    await tester.tap(find.text('Be right back'));
    await tester.pump();
    expect(conn.sentOf<Press>().single.controlId, macro);

    conn.push(const ControlState(available: true, values: {macro: {'running': 1.0}}));
    await tester.pump();
    await tester.pump();
    expect(spinner, findsOneWidget);
    conn.push(const ControlState(available: true, values: {macro: {'running': 0.0}}));
    await tester.pump();
    await tester.pump();
    expect(spinner, findsNothing);
    await closeDeck(tester, client);
  });

  testWidgets('a channel strip shows the buttons its edition has, and taps send their key', (tester) async {
    final values = ValueNotifier<Map<String, double>>(bananaStrip);
    final available = ValueNotifier(true);
    final tapped = <String>[];
    Future<void> pumpStrip(double width) => tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: SizedBox(
            width: width,
            height: 400,
            child: FaderTile(
              control: fixtureLibrary().control(micGain)!,
              values: values,
              available: available,
              level: ValueNotifier(const [-20.0, -20.0]),
              enabled: true,
              onChanged: (_) {},
              onToggle: (key) async => tapped.add(key),
            ),
          ),
        ),
      ),
    );

    await pumpStrip(200);
    expect(faderValue(tester), '-6.0 dB');
    expect([handleDb(0), handleDb(-6), handleDb(3.5)], ['0dB', '-6.0', '+3.5']);

    // Meter, fader and buttons sit with even gaps between them.
    final meter = tester.getRect(find.byType(LevelBars));
    final track = tester.getRect(find.byKey(const ValueKey('fader-track')));
    final buttons = tester.getRect(find.byType(StripButtons));
    expect(track.left - meter.right, moreOrLessEquals(buttons.left - track.right, epsilon: 0.5));
    for (final k in ['A1', 'A2', 'A3', 'B1', 'B2', 'mono', 'solo', 'mute']) {
      expect(find.byKey(ValueKey('strip-$k')), findsOneWidget, reason: k);
    }
    expect(find.byKey(const ValueKey('strip-A4')), findsNothing, reason: 'Banana has three A buses');
    expect(tester.getSemantics(find.byKey(const ValueKey('strip-A1'))), isSemantics(isToggled: true, label: 'A1'));

    await tester.tap(find.byKey(const ValueKey('strip-B1')));
    await tester.tap(find.byKey(const ValueKey('strip-mute')));
    expect(tapped, ['B1', 'mute']);

    // Voicemeeter Standard on a virtual strip: one A and one B bus, no mono.
    values.value = const {'gain': 0.0, 'mute': 0.0, 'solo': 0.0, 'A1': 0.0, 'B1': 1.0};
    await tester.pump();
    expect(find.text('A'), findsOneWidget);
    expect(find.text('B'), findsOneWidget);
    expect(find.byKey(const ValueKey('strip-mono')), findsNothing);

    // Too narrow for the panel: only mute stays.
    await pumpStrip(90);
    expect(find.byKey(const ValueKey('strip-mute')), findsOneWidget);
    expect(find.byKey(const ValueKey('strip-A1')), findsNothing);

    // Voicemeeter closed: the buttons stay but do nothing.
    available.value = false;
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('strip-mute')), warnIfMissed: false);
    expect(tapped, ['B1', 'mute']);
  });

  testWidgets('a strip button press names its key, and changed controls drop their values', (tester) async {
    final conn = FakeConnection();
    final client = await pumpDeck(tester, conn);
    final gain = client.library!.control(micGain)!;
    await client.press(gain, param: 'A2');
    expect(conn.sentOf<Press>().last.param, 'A2');
    expect(client.live.values(micGain).value['A1'], 1.0);

    final lib = client.library!;
    final next = ControlLibrary(
      version: lib.version + 1,
      controls: [
        for (final c in lib.controls)
          c.id == micGain ? c.copyWith(kind: const VmGainKind(VmTarget.strip(3))) : c,
      ],
    );
    expect(changedControls(lib, next), {micGain});
    conn.push(LibraryMessage(library: next));
    await tester.pump();
    await tester.pump();
    expect(client.live.values(micGain).value, isEmpty);
    expect(client.live.values(micMute).value, {'mute': 0.0});
    await closeDeck(tester, client);
  });

  testWidgets('edit mode adds and moves widgets, and Done saves to the PC', (tester) async {
    final conn = FakeConnection();
    final client = await pumpDeck(tester, conn);

    await tester.tap(find.byTooltip('Edit widgets'));
    await tester.pumpAndSettle();
    expect(find.text('Edit widgets'), findsOneWidget);
    expect(conn.sentOf<WatchMeters>().last.controlIds, isEmpty, reason: 'no meters stream while editing');

    // Move the mute toggle one cell to the right.
    final mute = find.byKey(const ValueKey(muteWidget));
    final cell = tester.getSize(mute);
    await tester.drag(mute, Offset(cell.width + 8, 0));
    await tester.pumpAndSettle();

    // Add the meter from the drawer; it lands on this page.
    await tester.tap(find.text('Add widget'));
    await tester.pumpAndSettle();
    expect(find.text('Placed'), findsNWidgets(4));
    await tester.tap(find.text('Speakers'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    final saved = conn.sentOf<SaveArrangement>().single.arrangement;
    final page = saved.pages[0].widgets;
    expect(page.firstWhere((w) => w.controlId == micMute).col, 2);
    expect(page.where((w) => w.controlId == '2c3d4e5f-6071-4829-93a4-b5c6d7e8f9a0'), hasLength(1));
    expect(find.text('Edit widgets'), findsNothing);
    expect(client.arrangement!.version, 4, reason: 'the PC echoed the stored copy');
    await closeDeck(tester, client);
  });

  testWidgets('a folder opens its pages, and back returns to where it was', (tester) async {
    final settings = DisplaySettings();
    final conn = FakeConnection();
    final client = await pumpDeck(tester, conn, settings: settings);

    await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('Speakers'), findsOneWidget);
    await tester.tap(find.text('Stream'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(AppBar, 'Stream'), findsOneWidget);
    expect(find.text('Gameplay'), findsOneWidget);
    expect(find.text('Record'), findsOneWidget);
    expect(find.text('Speakers'), findsNothing);
    expect(find.byType(PageDots), findsNothing, reason: 'the folder has one page');

    // Its controls work as on the deck.
    const record = '4e5f6071-8293-4a41-b5c6-d7e8f9a0b1c2';
    conn.push(const ControlState(available: true, obsAvailable: true, values: {record: {'active': 0.0}}));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('Record'));
    await tester.pump();
    expect(conn.sentOf<Press>().single.controlId, record);

    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.text('Speakers'), findsOneWidget, reason: 'back on page 2');
    expect(find.text('Desk PC'), findsOneWidget);

    // The system back gesture leaves the folder too.
    await tester.tap(find.text('Stream'));
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Speakers'), findsOneWidget);

    // Without the top bar, a corner button goes back.
    await tester.runAsync(() => settings.setHideTopBar(true));
    await tester.tap(find.text('Stream'));
    await tester.pumpAndSettle();
    expect(find.text('Record'), findsOneWidget);
    await tester.tap(find.text('Stream'));
    await tester.pumpAndSettle();
    expect(find.text('Speakers'), findsOneWidget);
    await closeDeck(tester, client);
  });

  testWidgets('edit mode makes a folder, moves a widget into it, and saves', (tester) async {
    final conn = FakeConnection();
    final client = await pumpDeck(tester, conn);
    await tester.tap(find.byTooltip('Edit widgets'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('New folder'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Name'), 'Audio');
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(find.text('Audio'), findsOneWidget);

    // Move the mute toggle into it.
    await tester.tap(find.byKey(const ValueKey(muteWidget)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Move into Audio'));
    await tester.pumpAndSettle();
    expect(find.text('Mic mute'), findsNothing);

    // Open it: the toggle is there, and Back returns to the deck.
    await tester.tap(find.text('Audio'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open folder'));
    await tester.pumpAndSettle();
    expect(find.text('Mic mute'), findsOneWidget);
    expect(find.text('Task Manager'), findsNothing);
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.text('Task Manager'), findsOneWidget);

    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    final saved = conn.sentOf<SaveArrangement>().single.arrangement;
    final audio = saved.folders.singleWhere((f) => f.name == 'Audio');
    expect(saved.pages[0].widgets.where((w) => w.folderId == audio.id), hasLength(1));
    expect(saved.pages[0].widgets.where((w) => w.controlId == micMute), isEmpty);
    expect(audio.pages.single.widgets.single.controlId, micMute);
    expect(saved.folders.map((f) => f.name), contains('Stream'), reason: 'the other folder is kept');

    // Live, the folder opens to the toggle.
    await tester.tap(find.text('Audio'));
    await tester.pumpAndSettle();
    expect(find.text('Mic mute'), findsOneWidget);
    await closeDeck(tester, client);
  });

  testWidgets('cancelling edit mode discards the changes', (tester) async {
    final conn = FakeConnection();
    final client = await pumpDeck(tester, conn);
    await tester.tap(find.byTooltip('Edit widgets'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey(muteWidget)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove from this phone'));
    await tester.pumpAndSettle();
    expect(find.text('Mic mute'), findsNothing);

    await tester.tap(find.byTooltip('Cancel'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    expect(find.text('Mic mute'), findsOneWidget);
    expect(conn.sentOf<SaveArrangement>(), isEmpty);
    await closeDeck(tester, client);
  });

  testWidgets('unpaired phone shows the pairing screen', (tester) async {
    final client = DeckClient(store: MemoryStore(), discovery: PcDiscovery());
    await client.init();
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider(create: (_) => PcDiscovery()),
          ChangeNotifierProvider.value(value: client),
        ],
        child: const RelayDeckMobileApp(),
      ),
    );
    expect(find.text('Scan QR code'), findsOneWidget);
    expect(find.text('Enter code'), findsOneWidget);
  });

  testWidgets('the top bar setting swaps the app bar for corner buttons', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final settings = DisplaySettings();
    final conn = FakeConnection();
    final client = await pumpDeck(tester, conn, settings: settings);
    expect(find.byType(AppBar), findsOneWidget);
    expect(find.text('Desk PC'), findsOneWidget);

    await tester.runAsync(() => settings.setHideTopBar(true));
    await tester.pump();
    expect(find.byType(AppBar), findsNothing);
    expect(find.text('Mic mute'), findsOneWidget);
    expect(find.byTooltip('Edit widgets'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.settings));
    await tester.pumpAndSettle();
    expect(find.text('Hide top bar'), findsOneWidget);
    expect(find.text('Forget this PC'), findsOneWidget);
    expect((await SharedPreferences.getInstance()).getBool('relaydeck.hideTopBar'), isTrue);
    await closeDeck(tester, client);
  });

  test('a phone removed on the PC forgets the pairing', () async {
    final store = MemoryStore()..server = paired;
    final client = DeckClient(
      store: store,
      discovery: PcDiscovery(),
      openSession: (s, {hosts}) async => throw RelayException('This device is not paired with this PC', authRejected: true),
    );
    await client.init();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(client.status, DeckStatus.unpaired);
    expect(client.server, isNull);
    expect(store.server, isNull);
    expect(client.lastError, contains('removed'));
    client.dispose();
  });

  test('an unreachable PC is reported offline with the cached deck kept', () async {
    final store = MemoryStore()
      ..server = paired
      ..library = fixtureLibrary()
      ..arrangement = fixtureArrangement();
    var attempts = 0;
    final client = DeckClient(
      store: store,
      discovery: _NoDiscovery(),
      openSession: (s, {hosts}) async {
        attempts++;
        throw RelayException('Cannot reach');
      },
    );
    await client.init();
    // Remembered addresses fail, then mDNS gets up to 3 s before going offline.
    await Future<void>.delayed(const Duration(milliseconds: 3500));
    expect(client.status, DeckStatus.offline);
    expect(client.library?.version, 7);
    expect(client.arrangement?.version, 3);
    expect(attempts, greaterThanOrEqualTo(1));
    await expectLater(client.press(client.library!.controls.first), throwsA(isA<RelayException>()));
    await expectLater(client.saveArrangement(client.arrangement!), throwsA(isA<RelayException>()));
    client.dispose();
  });
}

const muteWidget = 'aaaaaaaa-0000-4000-8000-000000000003';

/// The mute tile's icon, found by what it says to a screen reader.
Finder muteIcon(String label) => find.byWidgetPredicate((w) => w is Icon && w.semanticLabel == label);

/// The gain the fader shows on its handle, as its slider semantics report it.
String faderValue(WidgetTester tester) => tester.getSemantics(find.byKey(const ValueKey('fader-track'))).value;
