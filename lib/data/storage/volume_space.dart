import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

/// Bytes an ordinary process may still write to the volume that holds [path];
/// null when the system does not tell. [path] must exist.
///
/// The structures are read at fixed offsets: Dart has no portable declaration
/// for them, and the platform channels only exist on some of the runners.
int? volumeFreeBytes(String path) {
  try {
    if (Platform.isWindows) return _windows(path);
    if (Platform.isMacOS ||
        Platform.isIOS ||
        Platform.operatingSystem == 'tvos') {
      return _darwin(path);
    }
    return _statvfs(path);
  } catch (_) {
    return null;
  }
}

typedef _MallocC = Pointer<Uint8> Function(Size);
typedef _Malloc = Pointer<Uint8> Function(int);
typedef _FreeC = Void Function(Pointer<Uint8>);
typedef _Free = void Function(Pointer<Uint8>);
typedef _StatC = Int32 Function(Pointer<Uint8>, Pointer<Uint8>);
typedef _Stat = int Function(Pointer<Uint8>, Pointer<Uint8>);

final _process = DynamicLibrary.process();
final _malloc = _process.lookupFunction<_MallocC, _Malloc>('malloc');
final _free = _process.lookupFunction<_FreeC, _Free>('free');

/// Larger than statfs on Darwin (2168 bytes) and statvfs elsewhere.
const _bufferSize = 4096;

int? _stat(String path, _Stat call, int Function(Pointer<Uint8>) read) {
  final name = utf8.encode(path);
  final memory = _malloc(_bufferSize + name.length + 1);
  if (memory == nullptr) return null;
  try {
    final text = memory + _bufferSize;
    text.asTypedList(name.length + 1)
      ..setAll(0, name)
      ..[name.length] = 0;
    return call(text, memory) == 0 ? read(memory) : null;
  } finally {
    _free(memory);
  }
}

// struct statfs, 64-bit inodes: u32 f_bsize, i32 f_iosize, u64 f_blocks,
// f_bfree, f_bavail. The plain x86_64 symbol still has the old layout.
final _darwinStat = _process.lookupFunction<_StatC, _Stat>(
  _process.providesSymbol(r'statfs$INODE64') ? r'statfs$INODE64' : 'statfs',
);
int? _darwin(String path) => _stat(
  path,
  _darwinStat,
  (s) => s.cast<Uint32>().value * (s + 24).cast<Uint64>().value,
);

// struct statvfs64: unsigned long f_bsize, f_frsize, then f_blocks, f_bfree
// and f_bavail, which are 64 bits wide except on 32-bit Android.
final _linuxStat = _process.lookupFunction<_StatC, _Stat>(
  _process.providesSymbol('statvfs64') ? 'statvfs64' : 'statvfs',
);
int? _statvfs(String path) => _stat(path, _linuxStat, (s) {
  if (sizeOf<IntPtr>() == 8) {
    return (s + 8).cast<Uint64>().value * (s + 32).cast<Uint64>().value;
  }
  final block = (s + 4).cast<Uint32>().value;
  return block *
      (Platform.isAndroid
          ? (s + 16).cast<Uint32>().value
          : (s + 24).cast<Uint64>().value);
});

int? _windows(String path) {
  final kernel = DynamicLibrary.open('kernel32.dll');
  final allocate = kernel
      .lookupFunction<
        Pointer<Uint8> Function(Uint32, Size),
        Pointer<Uint8> Function(int, int)
      >('LocalAlloc');
  final release = kernel
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Uint8>),
        Pointer<Uint8> Function(Pointer<Uint8>)
      >('LocalFree');
  final query = kernel
      .lookupFunction<
        Int32 Function(
          Pointer<Uint16>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
        ),
        int Function(
          Pointer<Uint16>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
        )
      >('GetDiskFreeSpaceExW');
  final units = path.codeUnits;
  final memory = allocate(0, 8 + (units.length + 1) * 2);
  if (memory == nullptr) return null;
  try {
    final name = (memory + 8).cast<Uint16>();
    name.asTypedList(units.length + 1)
      ..setAll(0, units)
      ..[units.length] = 0;
    final available = memory.cast<Uint64>();
    return query(name, available, nullptr, nullptr) == 0
        ? null
        : available.value;
  } finally {
    release(memory);
  }
}
