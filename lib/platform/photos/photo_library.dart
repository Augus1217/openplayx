import 'package:flutter/services.dart';

/// The user does not let the app add pictures to the photo library.
class PhotoLibraryDenied implements Exception {
  const PhotoLibraryDenied();

  @override
  String toString() => 'PhotoLibraryDenied';
}

/// The photo library of a phone: Pictures/OpenPlayX on Android, Photos on iOS.
/// The app only adds pictures and never reads any.
abstract final class PhotoLibrary {
  static const channel = MethodChannel('openplayx/photo_library');

  /// Adds the PNG picture [bytes] as [name]. iOS asks for permission first;
  /// throws [PhotoLibraryDenied] without it.
  static Future<void> addPng(Uint8List bytes, {required String name}) async {
    try {
      await channel.invokeMethod<void>('addPng', {
        'bytes': bytes,
        'name': name,
      });
    } on PlatformException catch (error) {
      if (error.code == 'permission_denied') throw const PhotoLibraryDenied();
      rethrow;
    }
  }
}
