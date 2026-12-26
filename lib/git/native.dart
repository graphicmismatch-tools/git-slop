import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// libgit2 finds .gitconfig and known_hosts through HOME, which Android does not set.
/// Must run before the first libgit2 call.
void setNativeHome(String home) {
  if (Platform.isWindows) return; // USERPROFILE is always there
  final setenv = DynamicLibrary.process()
      .lookupFunction<Int Function(Pointer<Utf8>, Pointer<Utf8>, Int), int Function(Pointer<Utf8>, Pointer<Utf8>, int)>('setenv');
  using((a) => setenv('HOME'.toNativeUtf8(allocator: a), home.toNativeUtf8(allocator: a), 1));
}

/// A byte every isolate can see, used to cancel transfers.
class CancelFlag {
  final Pointer<Uint8> _p = calloc<Uint8>();
  int get address => _p.address;
  void clear() => _p.value = 0;
  void cancel() => _p.value = 1;
}
