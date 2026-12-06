/// Length-prefixed JSON framing: a `u32` length (big-endian on the network,
/// little-endian on the IPC pipe) followed by a UTF-8 JSON object.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

Uint8List encodeFrame(Map<String, dynamic> json, {Endian endian = Endian.big}) {
  final body = utf8.encode(jsonEncode(json));
  final out = Uint8List(4 + body.length);
  ByteData.sublistView(out).setUint32(0, body.length, endian);
  out.setRange(4, out.length, body);
  return out;
}

/// Splits a byte stream into decoded JSON objects.
class FrameDecoder extends StreamTransformerBase<List<int>, Map<String, dynamic>> {
  const FrameDecoder({this.endian = Endian.big, required this.maxFrame});

  final Endian endian;
  final int maxFrame;

  @override
  Stream<Map<String, dynamic>> bind(Stream<List<int>> stream) async* {
    final buffer = BytesBuilder(copy: false);
    var pending = Uint8List(0);
    await for (final chunk in stream) {
      buffer.add(pending);
      buffer.add(chunk);
      pending = buffer.takeBytes();
      var offset = 0;
      while (pending.length - offset >= 4) {
        final len = ByteData.sublistView(pending, offset, offset + 4).getUint32(0, endian);
        if (len > maxFrame) {
          throw FormatException('frame of $len bytes exceeds $maxFrame');
        }
        if (pending.length - offset - 4 < len) break;
        final body = Uint8List.sublistView(pending, offset + 4, offset + 4 + len);
        offset += 4 + len;
        yield jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
      }
      pending = Uint8List.fromList(Uint8List.sublistView(pending, offset));
    }
  }
}
