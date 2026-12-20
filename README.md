# sdk.jai

Standalone cross-compilation SDK installer for [Jai](https://github.com/Jai-Community/Jai-Community-Library).

Downloads and unpacks target SDKs for **Windows**, **macOS**, **Linux**, and **Android** from any host OS (Windows, macOS, Linux) with zero external CLI tool dependencies. Extraction is handled directly via bundled `libarchive` binaries in `lib/` and HTTP downloads use Jai's `Curl` module.

## Usage

Run directly at compile time with `jai`:

```sh
jai sdk.jai - -windows                 # Windows CRT + SDK x64 libraries (Microsoft VS manifest)
jai sdk.jai - -macos                   # Latest macOS SDK (Apple Software Update catalog)
jai sdk.jai - -linux                   # Linux x86_64 sysroot (Chromium Debian sysroot)
jai sdk.jai - -android                 # Android NDK + platform-tools + build-tools + platform
```

Multiple targets can be installed in one invocation:

```sh
jai sdk.jai - -windows -macos -linux -android
```

### Options

| Flag | Description |
| --- | --- |
| `-windows` | Download and extract Windows CRT + SDK x64 libraries. |
| `-macos` | Download and extract the macOS SDK. |
| `-linux` | Download and extract a Linux x86_64 sysroot. |
| `-android` | Download and extract Android NDK, platform-tools, build-tools, and platform. |
| `-list` | Show selected packages and download sizes without installing. |
| `-register` | Persist SDK environment variables (`HKCU\Environment` on Windows, shell profile on Linux/macOS). |
| `-output <dir>` | Override destination directory (single target only). |
| `-version <ver>` | Target SDK version to install (empty = latest; single target only). |
| `-help` | Print all available options. |

### Default Install Locations & Environment Variables

| Target | Environment Variable(s) | Default Directory |
| --- | --- | --- |
| Windows | `WINDOWS_SDK_PATH` | `<data_dir>/windows-sdk` |
| macOS | `MACOS_SDK_PATH`, `SDKROOT` | `<data_dir>/macos-sdk` |
| Linux | `LINUX_SYSROOT` | `<data_dir>/linux-sysroot` |
| Android | `ANDROID_HOME`, `ANDROID_NDK_HOME` | `<data_dir>/android-sdk` |

Where `<data_dir>` is:
- **Linux**: `$XDG_DATA_HOME` or `~/.local/share`
- **macOS**: `~/Library/Application Support`
- **Windows**: `%LOCALAPPDATA%`

### Standalone Executable

By default `sdk.jai` runs at compile time (`AT_COMPILE_TIME :: true`). Set `AT_COMPILE_TIME :: false` at the top of `sdk.jai` to compile it into a standalone runtime executable instead.

## Cross-Compilation Example

`example/` contains a minimal Jai program (`example/main.jai`) and a metaprogram (`example/build.jai`) that cross-compiles and links it for all four operating systems using the SDKs installed by `sdk.jai` and Jai's bundled `lld`.

```sh
# Build for the current host OS
jai example/build.jai

# Build for a specific target
jai example/build.jai - -target WINDOWS
jai example/build.jai - -target LINUX
jai example/build.jai - -target MACOS -cpu ARM64
jai example/build.jai - -target MACOS -cpu X64
jai example/build.jai - -target ANDROID -cpu ARM64

# Cross-compile for all targets (Windows x64, Linux x64, macOS arm64, macOS x64, Android arm64)
jai example/build.jai - -all
```

Outputs are written under `example/build/<os>_<cpu>/`.

## License

MIT (see [LICENSE](LICENSE)). Bundled `libarchive` binaries in `lib/` are licensed under the 2-clause BSD license (see [lib/LICENSE.libarchive](lib/LICENSE.libarchive)).
