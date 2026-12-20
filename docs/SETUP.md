# Setup (Windows & Android)

Platform folders (`android/` and `windows/`) **already exist** in this repository — do **not** run `flutter create`.

## 1. Required toolchain
- **Flutter SDK** (Stable — verified with `3.50.3` / Dart `3.14.3` at `E:\tools\flutter`)
- **JDK 17** (verified with Microsoft OpenJDK `17.0.21.1+2-LTS` at `E:\tools\jdk-17`)
- **Android SDK** (`platform-tools`, `platforms;android-36`, `build-tools;36.0.0`, verified at `%LOCALAPPDATA%\Android\Sdk`)
- **Git** (and optionally `gh` CLI for GitHub Actions)
- **Windows desktop builds only:**
  - Enable **Windows Developer Mode** (`start ms-settings:developers`) for plugin symlinks
  - **Visual Studio 2022 Build Tools** with the **Desktop development with C++** workload
  - **Inno Setup 6** (optional, for compiling `SyncTask-AI-Studio-Setup.exe`)

## 2. Configure local paths
`android/local.properties` is machine-specific (gitignored). Ensure it points to your local SDKs:
```properties
sdk.dir=C:\\Users\\<you>\\AppData\\Local\\Android\\Sdk
flutter.sdk=E:\\tools\\flutter
flutter.buildMode=release
flutter.versionName=0.1.0
flutter.versionCode=1
```

Configure Flutter & verify:
```powershell
flutter config --jdk-dir="E:\tools\jdk-17" --android-sdk="$env:LOCALAPPDATA\Android\Sdk"
flutter doctor -v
```

## 3. Install dependencies, analyze, and test
```powershell
flutter pub get
flutter analyze
flutter test
```
*(Note: On Flutter `3.50.3`, `flutter analyze` reports 0 errors and 0 warnings, plus 28 `info` hints about the new `package:material_ui/material_ui.dart` migration.)*

## 4. Run & build
```powershell
# Android (connected device or emulator)
flutter run -d <android-device-id>
flutter build apk --release --split-per-abi
adb install -r build\app\outputs\flutter-apk\app-arm64-v8a-release.apk

# Windows (requires VS C++ Build Tools + Developer Mode)
flutter run -d windows
flutter build windows --release
```

## 5. CI/CD builds
Pushing to `main` triggers `.github/workflows/build.yml`, which builds only **SyncTask AI Studio** (`com.synctask.aistudio` / `SyncTask AI Studio`) for Android (universal + `arm64-v8a`) and Windows (portable ZIP + Inno Setup `.exe`) and publishes an auto-versioned GitHub Release.
