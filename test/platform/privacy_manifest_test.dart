import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Apple rejects uploads that read the free disk space without a stated reason.
void main() {
  for (final platform in ['ios', 'tvos']) {
    test('$platform declares and bundles its use of the disk space API', () {
      final manifest = File('$platform/Runner/PrivacyInfo.xcprivacy')
          .readAsStringSync();
      expect(manifest, contains('NSPrivacyAccessedAPICategoryDiskSpace'));
      expect(manifest, contains('E174.1'), reason: 'checks before writing');
      expect(manifest, contains('85F4.1'), reason: 'shown in the settings');
      final resources = File('$platform/Runner.xcodeproj/project.pbxproj')
          .readAsStringSync()
          .split('/* Begin PBXResourcesBuildPhase section */')[1]
          .split('/* End PBXResourcesBuildPhase section */')[0];
      expect(resources, contains('PrivacyInfo.xcprivacy in Resources'));
    });
  }
}
