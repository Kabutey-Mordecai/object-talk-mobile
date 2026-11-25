# Contributing to Object Talk

Thanks for your interest in contributing to Object Talk! Whether you're reporting a bug, suggesting a feature, or submitting a pull request, your help is welcome.

## Ways to Contribute

- **Report bugs:** Open an issue with clear steps to reproduce, your device model, OS version, and relevant logs.
- **Suggest improvements:** Share ideas for persona prompts, UI/motion polish, voice/audio handling, or platform support.
- **Submit code:** Fix bugs, add tests, or implement features via pull requests.

## Prerequisites

- **Flutter SDK** with Dart `^3.13.4` (see `pubspec.yaml`).
- **Xcode** and CocoaPods (for iOS builds) or **Android Studio / JDK** (for Android builds).
- **A physical iOS or Android device** for end-to-end camera/AR testing — the AR viewfinder does not run in simulators.
- **A Firebase project** with Authentication (Google Sign-In), App Check, and Firebase AI Logic enabled.

## Getting Started

1. **Fork and clone** the repository:

   ```bash
   git clone https://github.com/<your-username>/object-talk-mobile.git
   cd object-talk-mobile
   ```

2. **Install dependencies:**

   ```bash
   flutter pub get
   ```

3. **Configure Firebase** (for running on a device):
   - **iOS:** Register your App Check debug token (printed in the Xcode console on launch) under **Firebase Console → App Check → Manage debug tokens**.
   - **Android:** Add your debug SHA-1 fingerprint to your Firebase Android app (`cd android && ./gradlew signingReport`) so Google Sign-In works.
   - Ensure **Firebase AI Logic** is enabled in your Firebase project.

4. **Run the app** on a connected physical device:

   ```bash
   flutter run
   ```

## Project Layout

```text
lib/
├── ai/             # Gemini identification, persona builder, and in-character chat
├── auth/           # Firebase Auth + Google Sign-In flow and sign-in screen
├── camera/         # AR viewfinder, scan flow, and hovering ObjectStage
├── conversation/   # Streaming chat state and bottom ConversationPanel UI
├── ui/             # Shared theme, palette, splash screen, and animated orb
├── vision/         # Subject cutout bridge (Vision on iOS, ML Kit on Android)
└── voice/          # Gemini TTS synthesis, audio playback, and speech-to-text
ios/Runner/AppDelegate.swift            # iOS Vision foreground subject cutout
android/.../MainActivity.kt             # Android ML Kit subject segmentation
test/                                   # Unit, widget, and brand-art golden tests
integration_test/                       # On-device AI smoke tests
```

## Development Guidelines

- **Code style:** Follow the lints in `analysis_options.yaml` (`flutter_lints`). Keep widgets and helpers focused and concise.
- **Tests:** Add or update tests in `test/` when changing parsing, prompt logic, conversation state, audio processing, or UI components.
- **Brand art goldens:** App icons and splash assets are rendered from the app's orb in `test/brand_art_test.dart`. If you change the orb or splash mark, regenerate them:

  ```bash
  flutter test test/brand_art_test.dart --update-goldens
  dart run flutter_launcher_icons && dart run flutter_native_splash:create
  ```

- **Commit messages:** Use short, descriptive Conventional Commit prefixes (for example, `feat:`, `fix:`, `chore:`, `docs:`, `test:`).
- **Keep secrets out of git:** Do not commit private keys, service account files, or personal debug tokens.

## Before Opening a Pull Request

Run static analysis and the test suite locally and make sure both pass cleanly:

```bash
flutter analyze && flutter test
```

When opening a PR:

1. Create a feature or fix branch from `main`.
2. Keep the PR focused on a single change.
3. Describe **what** changed and **why**, and include screenshots or a short recording for UI changes.

## License

By contributing to Object Talk, you agree that your contributions will be licensed under the [MIT License](LICENSE). Third-party assets retain their respective licenses (for example, the Gambarino font in `assets/fonts/FFL.txt`).
