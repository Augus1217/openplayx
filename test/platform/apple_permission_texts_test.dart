import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// A language without these texts shows the system's permission prompts in
/// English while the rest of the App is translated.
void main() {
  for (final platform in ['ios', 'macos', 'tvos']) {
    test('$platform explains its permissions in every language', () {
      final plist = File('$platform/Runner/Info.plist').readAsStringSync();
      final project = File('$platform/Runner.xcodeproj/project.pbxproj')
          .readAsStringSync();
      final permissions = {
        for (final match in RegExp(
          r'<key>(NS\w+UsageDescription)</key>',
        ).allMatches(plist))
          match[1]!,
      };
      final languages = [
        for (final match in RegExp(r'<string>([^<]+)</string>').allMatches(
          RegExp(
            r'<key>CFBundleLocalizations</key>\s*<array>(.*?)</array>',
            dotAll: true,
          ).firstMatch(plist)![1]!,
        ))
          match[1]!,
      ];
      expect(permissions, isNotEmpty);
      expect(languages, contains('ru'));
      // Info.plist itself holds the English texts.
      for (final language in languages.where((name) => name != 'en')) {
        final path = '$language.lproj/InfoPlist.strings';
        final file = File('$platform/Runner/$path');
        expect(file.existsSync(), isTrue, reason: file.path);
        final translated = {
          for (final match in RegExp(
            r'^(NS\w+) = "[^"]+";$',
            multiLine: true,
          ).allMatches(file.readAsStringSync()))
            match[1]!,
        };
        expect(translated, containsAll(permissions), reason: file.path);
        expect(project, contains(path), reason: '$platform: $path not built');
      }
    });
  }
}
