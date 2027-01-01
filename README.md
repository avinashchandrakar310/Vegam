# ⚡ Vegam — Ultra-Fast Offline Local File Transfer

**Zero-ad, open-source offline file sharing app** for **Android ↔ Android**, **Android ↔ macOS**, and **macOS ↔ macOS**. Built with a high-performance **Rust** networking engine and **Flutter** UI.

A fast, private, and bloat-free alternative to **AirDrop, Google Quick Share, SHAREit, and LocalSend**—designed to transfer large 4K videos, full folders, and heavy files over local Wi-Fi or Mobile Hotspot without internet or quality loss.

---

## 🚀 Why Vegam? (Problems It Solves)
- **True Cross-Platform & Same-Platform Support:** Seamlessly transfer files between **Android to Android**, **Android to Mac**, and **Mac to Mac**.
- **Blazing Fast 4-Stream Parallel Rust TCP Engine:** Unlike single-threaded transfer apps, Vegam saturates your local hardware—hitting **80–100+ MB/s** on Mac/Wi-Fi 6 and **30–45 MB/s** over a standard mobile hotspot.
- **Zero-Drop Background Transfers:** Built-in Android Foreground Service (`WakeLock` + `WifiLock`) and macOS `caffeinate` prevent transfers from failing or pausing when your screen turns off or the app is minimized.
- **Auto LAN Discovery & Real Device Names:** Instantly detects nearby devices on the same Wi-Fi or hotspot using their actual device names—no manual IP typing required.
- **Smart Auto-Sorting:** Automatically organizes incoming files into neat folders (`Videos`, `Images`, `Audio`, `Documents`, and `Archives`) instead of dumping everything into one messy folder.
- **100% Offline, Private & Ad-Free:** No cloud uploads, no tracking, no file compression, and zero ads.

---

## 📦 Download Latest Release (v1.4.2)
Get the ready-to-install binaries from the **[Releases](../../releases)** tab:
- **Android:** Download the latest `.apk`
- **macOS:** Download the latest `.dmg` (Apple Silicon & Intel)

---

## 🛠️ Build from Source
1. **Prerequisites:** Install the [Flutter SDK](https://flutter.dev) (3.x+) and the [Rust Toolchain](https://rust-lang.org) (`cargo`).
2. **Clone the repository:**
   ```bash
   git clone https://github.com
   cd vegam
