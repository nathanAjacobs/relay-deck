import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import 'state/core_controller.dart';
import 'ui/home.dart';

void main() {
  runApp(
    ChangeNotifierProvider(
      create: (_) => CoreController()..start(),
      child: const RelayDeckApp(),
    ),
  );
}

class RelayDeckApp extends StatelessWidget {
  const RelayDeckApp({super.key});

  @override
  Widget build(BuildContext context) {
    ThemeData theme(Brightness b) =>
        ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF3B82F6), brightness: b));
    return MaterialApp(
      title: 'Relay Deck',
      debugShowCheckedModeBanner: false,
      theme: theme(Brightness.light),
      darkTheme: theme(Brightness.dark),
      home: const HomePage(),
    );
  }
}
