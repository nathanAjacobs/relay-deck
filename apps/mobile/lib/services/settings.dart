import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// How the deck uses the screen. Kept in plain preferences on this phone.
class DisplaySettings extends ChangeNotifier {
  static const _systemBarsKey = 'relaydeck.hideSystemBars';
  static const _topBarKey = 'relaydeck.hideTopBar';

  /// Hide Android's status and navigation bars (immersive mode).
  bool hideSystemBars = true;

  /// Hide the deck's own bar with the PC name and connection status.
  bool hideTopBar = false;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    hideSystemBars = prefs.getBool(_systemBarsKey) ?? hideSystemBars;
    hideTopBar = prefs.getBool(_topBarKey) ?? hideTopBar;
    applySystemUi();
    notifyListeners();
  }

  Future<void> setHideSystemBars(bool value) async {
    hideSystemBars = value;
    applySystemUi();
    notifyListeners();
    await (await SharedPreferences.getInstance()).setBool(_systemBarsKey, value);
  }

  Future<void> setHideTopBar(bool value) async {
    hideTopBar = value;
    notifyListeners();
    await (await SharedPreferences.getInstance()).setBool(_topBarKey, value);
  }

  /// Applies [hideSystemBars]. Called again on resume, because Android can
  /// show the bars while the app is in the background.
  void applySystemUi() {
    SystemChrome.setEnabledSystemUIMode(hideSystemBars ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge)
        .catchError((_) {});
  }
}
