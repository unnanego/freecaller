# CarPlay

`ios/Runner/CarPlaySceneDelegate.swift` shows two lists on the car's screen, recent calls and contacts; a tap calls by
voice. During a call CarPlay draws its own call screen, from CallKit. Apple gives calling apps no way to show live video.

The icon appears in a car only when the app is signed with `com.apple.developer.carplay-communication`, which Apple
grants on request:

1. The account holder asks for it at https://developer.apple.com/carplay (category: communication, VoIP calling) and
   accepts the CarPlay Entitlement Addendum.
2. When Apple approves: Certificates, IDs & Profiles → Identifiers → `com.unnanego.freecaller` → enable CarPlay
   communication.
3. Move the key from `RunnerCarPlay.entitlements` to `Runner.entitlements`, delete the former and its two
   `[sdk=iphonesimulator*]` lines in `ios/Flutter/*.xcconfig`.

Until then only simulator builds carry the entitlement: with it, a build for a real phone would not sign.
