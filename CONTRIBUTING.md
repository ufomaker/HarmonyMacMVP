# Contributing

Issues and pull requests are welcome.

## Development setup

1. Use macOS 13 or newer with Xcode Command Line Tools.
2. Install Android SDK Platform Tools for ADB support.
3. Use JDK 17 or newer for the Android companion module.
4. Use DevEco Studio when changing or building the HarmonyOS module.

## Before opening a pull request

```bash
cd mac
swift build -c release

cd ../android-companion
./gradlew :app:assembleDebug
```

When changing the HarmonyOS module, also build it in DevEco Studio or run
`phone/build_hap.sh` with a configured HarmonyOS SDK.

Do not commit signing certificates, debug authorization data, local device
addresses, generated applications, APK/HAP files or personal screenshots.
