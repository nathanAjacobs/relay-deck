/// Minimal Win32 named-pipe client.
///
/// A background isolate polls `PeekNamedPipe` and calls `ReadFile` only when
/// bytes are waiting, so a read never blocks; writes happen on the caller's
/// isolate on the same synchronous handle. This avoids overlapped I/O, whose
/// control flow depends on `GetLastError`, which Dart FFI does not preserve
/// reliably in a spawned isolate.
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:io' show sleep;
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

// ---------------------------------------------------------------- bindings

final _kernel32 = DynamicLibrary.open('kernel32.dll');
final _advapi32 = DynamicLibrary.open('advapi32.dll');

final _createFile = _kernel32.lookupFunction<
  Pointer<Void> Function(Pointer<Utf16>, Uint32, Uint32, Pointer<Void>, Uint32, Uint32, Pointer<Void>),
  Pointer<Void> Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, Pointer<Void>)
>('CreateFileW', isLeaf: true);
final _readFile = _kernel32.lookupFunction<
  Int32 Function(Pointer<Void>, Pointer<Uint8>, Uint32, Pointer<Uint32>, Pointer<Void>),
  int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<Void>)
>('ReadFile');
final _writeFile = _kernel32.lookupFunction<
  Int32 Function(Pointer<Void>, Pointer<Uint8>, Uint32, Pointer<Uint32>, Pointer<Void>),
  int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<Void>)
>('WriteFile');
final _peekNamedPipe = _kernel32.lookupFunction<
  Int32 Function(Pointer<Void>, Pointer<Void>, Uint32, Pointer<Uint32>, Pointer<Uint32>, Pointer<Uint32>),
  int Function(Pointer<Void>, Pointer<Void>, int, Pointer<Uint32>, Pointer<Uint32>, Pointer<Uint32>)
>('PeekNamedPipe', isLeaf: true);
final _closeHandle = _kernel32.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
  'CloseHandle',
  isLeaf: true,
);
final _getLastError = _kernel32.lookupFunction<Uint32 Function(), int Function()>('GetLastError', isLeaf: true);
final _waitNamedPipe = _kernel32
    .lookupFunction<Int32 Function(Pointer<Utf16>, Uint32), int Function(Pointer<Utf16>, int)>('WaitNamedPipeW');
final _getCurrentProcess = _kernel32.lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
  'GetCurrentProcess',
  isLeaf: true,
);
final _localFree = _kernel32.lookupFunction<Pointer<Void> Function(Pointer<Void>), Pointer<Void> Function(Pointer<Void>)>(
  'LocalFree',
  isLeaf: true,
);
final _openProcessToken = _advapi32.lookupFunction<
  Int32 Function(Pointer<Void>, Uint32, Pointer<Pointer<Void>>),
  int Function(Pointer<Void>, int, Pointer<Pointer<Void>>)
>('OpenProcessToken', isLeaf: true);
final _getTokenInformation = _advapi32.lookupFunction<
  Int32 Function(Pointer<Void>, Int32, Pointer<Void>, Uint32, Pointer<Uint32>),
  int Function(Pointer<Void>, int, Pointer<Void>, int, Pointer<Uint32>)
>('GetTokenInformation', isLeaf: true);
final _convertSidToStringSid = _advapi32.lookupFunction<
  Int32 Function(Pointer<Void>, Pointer<Pointer<Utf16>>),
  int Function(Pointer<Void>, Pointer<Pointer<Utf16>>)
>('ConvertSidToStringSidW', isLeaf: true);

const _genericRead = 0x80000000;
const _genericWrite = 0x40000000;
const _openExisting = 3;
const _tokenQuery = 0x0008;
const _tokenUser = 1;
const _errorPipeBusy = 231;
const _invalidHandle = -1;

/// Top-level finals bind lazily, and binding resets the thread's last-error
/// value. Touch the bindings up front so GetLastError (used only for error
/// messages) reports the error of the call just made.
var _resolved = false;
void _resolveBindings() {
  if (_resolved) return;
  for (final f in <Object>[
    _createFile, _readFile, _writeFile, _peekNamedPipe, _closeHandle, _getLastError, _waitNamedPipe,
    _getCurrentProcess, _localFree, _openProcessToken, _getTokenInformation, _convertSidToStringSid,
  ]) {
    f.hashCode;
  }
  _resolved = true;
}

// ---------------------------------------------------------------- helpers

class PipeException implements Exception {
  PipeException(this.message, [this.code = 0]);
  final String message;

  /// Win32 error code, when known (informational only).
  final int code;

  @override
  String toString() => code == 0 ? message : '$message (error $code)';
}

/// The string SID (`S-1-5-21-...`) of the current user.
String currentUserSid() => using((arena) {
  _resolveBindings();
  final token = arena<Pointer<Void>>();
  if (_openProcessToken(_getCurrentProcess(), _tokenQuery, token) == 0) {
    throw PipeException('OpenProcessToken failed', _getLastError());
  }
  try {
    final len = arena<Uint32>();
    _getTokenInformation(token.value, _tokenUser, nullptr, 0, len);
    final buf = arena<Uint8>(len.value);
    if (_getTokenInformation(token.value, _tokenUser, buf.cast(), len.value, len) == 0) {
      throw PipeException('GetTokenInformation failed', _getLastError());
    }
    // TOKEN_USER starts with SID_AND_ATTRIBUTES, whose first field is the PSID.
    final sid = buf.cast<Pointer<Void>>().value;
    final str = arena<Pointer<Utf16>>();
    if (_convertSidToStringSid(sid, str) == 0) {
      throw PipeException('ConvertSidToStringSidW failed', _getLastError());
    }
    final result = str.value.toDartString();
    _localFree(str.value.cast());
    return result;
  } finally {
    _closeHandle(token.value);
  }
});

// ---------------------------------------------------------------- client

class PipeConnection {
  PipeConnection._(this._handle, this._incoming, this._stopReader, this._readerExit);

  final Pointer<Void> _handle;
  final Stream<Uint8List> _incoming;
  final SendPort _stopReader;
  final ReceivePort _readerExit;
  bool _closed = false;

  /// Bytes read from the pipe. Closes when the pipe breaks or [close] is called.
  Stream<Uint8List> get incoming => _incoming;

  /// Opens `\\.\pipe\<name>`; throws [PipeException] if nothing serves it.
  static Future<PipeConnection> open(String name) async {
    _resolveBindings();
    final path = '\\\\.\\pipe\\$name';
    final handle = using((arena) {
      final p = path.toNativeUtf16(allocator: arena);
      for (var attempt = 0; ; attempt++) {
        final h = _createFile(p, _genericRead | _genericWrite, 0, nullptr, _openExisting, 0, nullptr);
        if (h.address != _invalidHandle) return h;
        final err = _getLastError();
        if (err == _errorPipeBusy && attempt < 3) {
          _waitNamedPipe(p, 1000);
          continue;
        }
        throw PipeException('Cannot open $path', err);
      }
    });

    final controller = StreamController<Uint8List>();
    final dataPort = ReceivePort();
    final exitPort = ReceivePort();
    final stopCompleter = Completer<SendPort>();
    dataPort.listen((msg) {
      if (msg is SendPort) {
        stopCompleter.complete(msg);
      } else if (msg is TransferableTypedData) {
        controller.add(msg.materialize().asUint8List());
      } else {
        dataPort.close();
        controller.close();
      }
    });
    await Isolate.spawn(_readerMain, (dataPort.sendPort, handle.address), onExit: exitPort.sendPort);
    return PipeConnection._(handle, controller.stream, await stopCompleter.future, exitPort);
  }

  /// Writes all of [bytes]. Throws [PipeException] if the pipe is gone.
  void write(Uint8List bytes) {
    if (_closed) throw PipeException('pipe closed');
    _resolveBindings();
    using((arena) {
      final buf = arena<Uint8>(bytes.length);
      buf.asTypedList(bytes.length).setAll(0, bytes);
      final written = arena<Uint32>();
      var offset = 0;
      while (offset < bytes.length) {
        if (_writeFile(_handle, buf + offset, bytes.length - offset, written, nullptr) == 0 || written.value == 0) {
          throw PipeException('Writing to the core failed', _getLastError());
        }
        offset += written.value;
      }
    });
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _stopReader.send(null);
    // Let the reader stop polling before the handle goes away.
    await _readerExit.first.timeout(const Duration(seconds: 2), onTimeout: () => null);
    _closeHandle(_handle);
  }
}

Future<void> _readerMain((SendPort, int) args) async {
  _resolveBindings();
  final (port, address) = args;
  final handle = Pointer<Void>.fromAddress(address);
  var stop = false;
  final stopPort = ReceivePort()..listen((_) => stop = true);
  port.send(stopPort.sendPort);

  const size = 64 * 1024;
  final buf = calloc<Uint8>(size);
  final avail = calloc<Uint32>();
  final n = calloc<Uint32>();
  var idle = 0;
  try {
    while (!stop) {
      if (_peekNamedPipe(handle, nullptr, 0, nullptr, avail, nullptr) == 0) break; // pipe closed
      if (avail.value == 0) {
        // Poll quickly right after traffic, then back off to 15 ms.
        idle++;
        sleep(Duration(milliseconds: idle < 50 ? 1 : 15));
        // Yield so the stop message can be delivered.
        await Future<void>.delayed(Duration.zero);
        continue;
      }
      idle = 0;
      final want = avail.value < size ? avail.value : size;
      // Never blocks: at least `want` bytes are waiting.
      if (_readFile(handle, buf, want, n, nullptr) == 0) break;
      if (n.value > 0) {
        port.send(TransferableTypedData.fromList([Uint8List.fromList(buf.asTypedList(n.value))]));
      }
    }
  } finally {
    calloc.free(buf);
    calloc.free(avail);
    calloc.free(n);
    stopPort.close();
    port.send(null);
  }
}
