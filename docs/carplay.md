# CarPlay

`ios/Runner/CarPlaySceneDelegate.swift` shows two lists on the car's screen, recent calls and contacts; a tap calls by
voice. During a call CarPlay draws its own call screen, from CallKit. Apple gives calling apps no way to show live video.

The icon appears in a car because the app is signed with `com.apple.developer.carplay-communication`. Apple granted it to
the account on 2026-12-27; it is enabled on the App ID `com.unnanego.freecaller` and set in `Runner.entitlements`.

To test without a car: iPhone on a cable, Xcode's Device Hub → select the iPhone → Device → CarPlay Simulator. Simulated
iPhones have no CarPlay in Xcode 27.
