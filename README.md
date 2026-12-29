# Vegam — Ultra-Fast Offline Local File Transfer

Zero-ad, open-source offline file transfer app for **Android** and **macOS** built with **Rust** and **Flutter**.

## Key Features
- **4-Stream Parallel Rust TCP Engine:** Saturates local Wi-Fi hardware (80–100+ MB/s on Mac/Wi-Fi 6, 30–45 MB/s on mobile hotspots).
- **Zero-Drop Background Transfers:** Android Foreground Service (WakeLock + WifiLock) & macOS caffeinate keep transfers running when minimized or screen-off.
- **Auto LAN Discovery & Real Device Names:** Instant peer discovery with actual device names.
- **Smart Auto-Sorting:** Automatically organizes received files into Videos, Images, Audio, Documents, and Archives folders.

## Download Latest Release (v1.3.0)
- Download the latest Android .apk and macOS .dmg from the **Releases** tab on this repository.

## Build from Source
1. Install Flutter SDK (3.x+) and Rust Toolchain (cargo).
2. Run: flutter pub get
3. Run: flutter build apk --release (or flutter build macos --release)

## License
MIT License — Built by **Avinash Labs** (@avinashlabs.io)
