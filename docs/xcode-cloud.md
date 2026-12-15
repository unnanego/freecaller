# Xcode Cloud

Xcode Cloud builds the iOS app (with the watch app and Siri intents inside it) from GitHub (`unnanego/freecaller`) and
sends it to TestFlight. `ios/ci_scripts/ci_post_clone.sh` installs CocoaPods and Flutter (pinned version), generates
the files Flutter makes for Xcode and runs `pod install`; Xcode Cloud then archives the `Runner` scheme of
`ios/Runner.xcworkspace` itself.

## One-time setup (in Xcode, signed in with the team account)

1. Open `ios/Runner.xcworkspace` in Xcode (run `flutter build ios --config-only` and `cd ios && pod install` first if it
   complains about missing files).
2. Report navigator (⌘9) → **Cloud** → **Get Started** (or Product → Xcode Cloud → Create Workflow), product **Runner**,
   app **Freecaller**. Let Xcode connect the GitHub repository when it asks.
3. In the workflow: start condition **Branch Changes → main**; action **Archive**, iOS, scheme Runner, distribution
   **App Store Connect** (not plain Build: that never reaches TestFlight).
4. App Store Connect → Freecaller → Xcode Cloud → Settings → **Build Number**: set the next one above the last uploaded
   build (26 for 1.1.7). Xcode Cloud counts up from there. After a manual upload, raise it above that build again.

Claude can add the "don't build if only these change" exclusions through the App Store Connect API once the workflow
exists: `deploy/`, `functions/`, `docs/`, `android/`, `tools/`, `design_handoff_caller_app/`, `*.md`.

## Notes

- Signing: Xcode Cloud manages certificates and profiles for every target (app, watch app, Siri intents).
- Updating Flutter: change `FLUTTER_VERSION` in `ios/ci_scripts/ci_post_clone.sh` together with the local one.
- The build uses the production server (`PB_URL` default in `lib/core/config.dart`).
