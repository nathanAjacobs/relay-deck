import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import 'services/deck_client.dart';
import 'services/discovery.dart';
import 'services/settings.dart';
import 'services/store.dart';
import 'ui/deck_screen.dart';
import 'ui/pair_screen.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final settings = DisplaySettings();
  await settings.load();
  final discovery = PcDiscovery();
  final client = DeckClient(store: DeviceDeckStore(), discovery: discovery)..init();
  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: discovery),
        ChangeNotifierProvider.value(value: client),
        ChangeNotifierProvider.value(value: settings),
      ],
      child: const RelayDeckMobileApp(),
    ),
  );
}

class RelayDeckMobileApp extends StatefulWidget {
  const RelayDeckMobileApp({super.key});

  @override
  State<RelayDeckMobileApp> createState() => _RelayDeckMobileAppState();
}

class _RelayDeckMobileAppState extends State<RelayDeckMobileApp> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final client = context.read<DeckClient>();
    switch (state) {
      case AppLifecycleState.resumed:
        context.read<DisplaySettings>().applySystemUi();
        client.resume();
      case AppLifecycleState.paused || AppLifecycleState.detached:
        client.pause();
      default:
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    ThemeData theme(Brightness b) =>
        ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF3B82F6), brightness: b));
    final paired = context.select<DeckClient, bool>((c) => c.server != null);
    return MaterialApp(
      title: 'Relay Deck',
      debugShowCheckedModeBanner: false,
      theme: theme(Brightness.light),
      darkTheme: theme(Brightness.dark),
      themeMode: ThemeMode.dark,
      home: paired ? const DeckScreen() : const PairScreen(),
    );
  }
}
