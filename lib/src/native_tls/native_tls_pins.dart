// In-repo SHA-256 pins for GitHub Release native TLS helpers.
//
// Update with:
//   dart run tool/update_native_tls_pins.dart --from-dir <ci-artifacts>
// Prefer hashing the exact CI / Release zip members that will be
// published for nativeTlsPinnedReleaseTag, then commit this file before
// tagging that release.

/// Release tag whose helpers are pinned below.
///
/// This may be older than the package version when native code is unchanged.
const String nativeTlsPinnedReleaseTag = 'v0.5.12';

/// Map of `<os>/<arch>` → lowercase hex SHA-256 of the dynamic library.
///
/// Keys match [nativeTlsPinKey].
const Map<String, String> nativeTlsPinnedSha256 = {
  'android/arm':
      'd4982d71230a5c3bce437c2640d5d3c076aa0176007d21f0570558d9092a2c91',
  'android/arm64':
      '2840f4dc1cfe0fcfc44393ab32179f26a8e3fd3d0ff2ede5527ad13f939acba9',
  'android/x64':
      'c80113bfd3150b587c7ed912eb832b7fef397c9f94b909b95abd2502361a6957',
  'ios/iphoneos/arm64':
      'aec3ba40e7c570af8d21453cbdb2a6b4df7967cc2e4b456ee0bbac9421e5996f',
  'ios/iphonesimulator/arm64':
      'bf3c668dcc064fd90ed8e5dca4158f2355268abe0b1a010a800d3dd805303b81',
  'ios/iphonesimulator/x64':
      '28ffe78848b5dff9ef0334bae18ad766a668b1da2af851bb9877b27bcbf056fa',
  'linux/x64':
      '3c452f095d78d73a6c7eb7cd1b946dabc0e68d0dc0a0d36296bba4e79ba6c29d',
  'macos/arm64':
      'dee5fa19999a8fef849b992f9478e51631e05cf75482f6835e99ce2764b86658',
  'macos/x64':
      '0086e2ecced0d4cd73e2c1ef2d92773fd81894a64de5b455b55cf3ca2559421d',
  'windows/x64':
      '6e34ad9aa4a36b6b2cedbb950274969d8856c79ea3db306aff3ce3715c0e5777',
};

/// Stable pin map key for a native-assets target.
String nativeTlsPinKey({
  required String operatingSystem,
  required String architecture,
  String? platformVariant,
}) => platformVariant == null
    ? '$operatingSystem/$architecture'
    : '$operatingSystem/$platformVariant/$architecture';

/// Returns the pinned SHA-256 for [releaseTag] + target, or `null` if absent.
String? nativeTlsPinnedDigest({
  required String releaseTag,
  required String operatingSystem,
  required String architecture,
  String? platformVariant,
}) {
  if (releaseTag != nativeTlsPinnedReleaseTag) return null;
  return nativeTlsPinnedSha256[nativeTlsPinKey(
    operatingSystem: operatingSystem,
    architecture: architecture,
    platformVariant: platformVariant,
  )];
}
