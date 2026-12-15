#!/bin/sh
# Xcode Cloud runs this right after cloning, before it resolves packages and builds the Runner scheme. Xcode Cloud has
# no Flutter or CocoaPods, and the files they generate aren't in git (Flutter/Generated.xcconfig, ios/Pods), so this
# installs both and generates them.
#
# Keep FLUTTER_VERSION the same as the local `flutter --version` used for releases.
# The build number (CFBundleVersion) is Xcode Cloud's own: set its next build number in App Store Connect (see
# docs/xcode-cloud.md) above the last uploaded build.
set -e

FLUTTER_VERSION=3.44.6

# CocoaPods first: Flutter may run pod install itself during the config build.
HOMEBREW_NO_AUTO_UPDATE=1 brew install cocoapods

cd "$CI_PRIMARY_REPOSITORY_PATH"
git clone https://github.com/flutter/flutter.git --depth 1 --branch "$FLUTTER_VERSION" "$HOME/flutter"
export PATH="$PATH:$HOME/flutter/bin"
flutter config --no-analytics
flutter precache --ios
flutter pub get
# Writes Generated.xcconfig (release, version from pubspec.yaml) and the plugins' Swift package.
flutter build ios --config-only --release --no-codesign
cd ios && pod install
