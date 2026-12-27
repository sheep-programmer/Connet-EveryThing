import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// Check what dyld actually loads after signing. A valid signature and a
/// matching symbol list alone do not guarantee that the image can be opened.
void main(List<String> args) {
  final lib = DynamicLibrary.open(File(args.single).absolute.path);
  final abi = lib.lookupFunction<Uint32 Function(), int Function()>(
    'cet_abi_version',
  );
  final create = lib
      .lookupFunction<
        Pointer<Void> Function(Pointer<Utf8>),
        Pointer<Void> Function(Pointer<Utf8>)
      >('cet_core_new');
  final info = lib
      .lookupFunction<
        Pointer<Utf8> Function(Pointer<Void>),
        Pointer<Utf8> Function(Pointer<Void>)
      >('cet_core_info');
  final release = lib
      .lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('cet_core_free');
  final freeString = lib
      .lookupFunction<
        Void Function(Pointer<Utf8>),
        void Function(Pointer<Utf8>)
      >('cet_string_free');
  if (abi() != 1) throw StateError('Unexpected CET ABI');
  final root = Directory.systemTemp.createTempSync('cet-mac-runtime-');
  final config = jsonEncode({
    'mode': 'local',
    'data_dir': root.path,
    'tick_ms': 0,
  }).toNativeUtf8();
  try {
    final handle = create(config);
    if (handle == nullptr) throw StateError('Cannot start packaged core');
    try {
      final ptr = info(handle);
      if (ptr == nullptr) throw StateError('Missing core info');
      try {
        final data = jsonDecode(ptr.toDartString()) as Map;
        if (data['backend'] != 'rust' ||
            data['mode'] != 'local' ||
            data['abi_version'] != abi()) {
          throw StateError('Expected local Rust backend');
        }
        stdout.writeln('CET local runtime ${data['version']} / ABI ${abi()}');
      } finally {
        freeString(ptr);
      }
    } finally {
      release(handle);
    }
  } finally {
    malloc.free(config);
    root.deleteSync(recursive: true);
  }
}
