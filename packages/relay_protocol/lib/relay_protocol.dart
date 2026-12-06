/// Relay Deck protocol: models, framing and crypto shared by the desktop and
/// mobile apps. The Rust side lives in `core/crates/relay-model` and
/// `core/crates/relay-net`; `protocol/fixtures` keeps the two in sync.
library;

export 'src/arrangement.dart';
export 'src/crypto.dart';
export 'src/framing.dart';
export 'src/ids.dart';
export 'src/ipc.dart';
export 'src/library.dart';
export 'src/net_messages.dart';
export 'src/pair_uri.dart';
