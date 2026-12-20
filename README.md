# Moonshine

Moonshine is a personal fork of [Moonlight PC](https://github.com/moonlight-stream/moonlight-qt), currently based on Moonlight 6.2.0, for independent features while continuing to track upstream changes. It streams games and applications from PCs running [Sunshine](https://github.com/LizardByte/Sunshine) or NVIDIA GameStream.

Licensed under GPL-3.0; see [LICENSE](LICENSE). Credit goes to the Moonlight project and its contributors, and to Andy Grundman, whose CoreAudio spatial audio and Metal frame pacing work is integrated in this fork.

## Tracking upstream

The `upstream` remote tracks Moonlight. To bring in upstream changes:

```sh
git fetch upstream && git merge upstream/master
```

Moonshine uses its own application identity and settings store. On first launch it copies all settings from Moonlight if its own store is empty, leaving Moonlight’s settings intact for side-by-side use. Automatic update checks are disabled until a compatible Moonshine update feed is available.

## Features
 - Hardware accelerated video decoding on Windows, Mac, and Linux
 - H.264, HEVC, and AV1 codec support (AV1 requires Sunshine and a supported host GPU)
 - YUV 4:4:4 support (Sunshine only)
 - HDR streaming support
 - 7.1 surround sound audio support
 - 10-point multitouch support (Sunshine only)
 - Gamepad support with force feedback and motion controls for up to 16 players
 - Support for both pointer capture (for games) and direct mouse control (for remote desktop)
 - Support for passing system-wide keyboard shortcuts like Alt+Tab to the host
 
### Metal rendering on macOS

**Limit fullscreen Metal rendering to native display resolution** is enabled by default. On scaled HiDPI displays where macOS uses a larger backing surface than the panel, Moonshine draws fullscreen video at the panel resolution. The host stream and macOS scaling stay unchanged. Disable the option to compare image quality or restore the original backing size.

**Present at the earliest available refresh** is enabled by default for Immediate pacing with fixed V-sync. Metal presents as soon as the display allows. If several decoded frames arrive while the renderer is busy, Moonshine keeps the newest one. The frame pacer counts the skipped frames separately from network loss. Display-locked pacing, variable refresh rate and V-sync off keep their usual timing.

Use **Ctrl+Option+Shift+P** during a fixed-refresh Immediate stream to switch between earliest and scheduled presentation. Allow a second for the switch. It lasts for the current stream. The session log reports separate P50 and P95 times for each mode under **Metal fixed Immediate**. Compare similar scenes on the same display. Zero or invalid display timestamps are counted separately and excluded from latency measurements.

### Monitoring a stream on macOS

Use **Ctrl+Option+Shift+S** for text stats. With Metal, **Ctrl+Option+Shift+G** toggles the graphs for the current stream. To enable them by default, select **Show performance graphs** in Settings.

To check fullscreen presentation, enable **Show Apple’s Metal performance HUD** in Settings, then quit and reopen Moonshine. Look beside the layer size for **Direct** or **Composited**. macOS decides which path to use. This diagnostic is off by default and applies to the whole app. Disable it and restart after testing.

The text overlay shows the median (P50), P95 and P99 over the last two one-second windows. The session log summarizes visible playback, excluding time the Metal window was hidden. **First packet to display** measures each new frame from the first incoming video packet to Metal's presentation timestamp. It excludes host rendering, upstream network time and physical panel response. GPU execution overlaps the submit-to-display interval, so do not sum the rows.

**Delay trend** compares when video frames finish arriving with the host's frame timestamps. A sustained +10 ms/s means frames are falling about 10 ms further behind each second. Negative values indicate catch-up. Network queues, host timing and frame reassembly can all influence the estimate. The graph does not change your bitrate.

The estimator and overlapping audio startup are adapted from [Luma patches 0049 and 0048](https://github.com/yozcinar/moonlight-qt/tree/beta-32). Failed packet submissions use [Moonlight's decoder recovery fix](https://github.com/moonlight-stream/moonlight-qt/commit/127e1d24ea).

### Microphone forwarding

In **Settings → Audio Settings**, enable **Stream client microphone to host** and choose a microphone or the system default. This is off by default. When enabled, Moonshine forwards audio throughout each compatible stream, including while the window is in the background. On macOS, allow microphone access when prompted.

This uses the [DuoStream/moonlight-mic](https://github.com/DuoStream/moonlight-mic) protocol. The host needs a compatible Apollo build and Steam audio drivers. Select **Microphone (Steam Streaming Microphone)** in the host voice app. Stock hosts that do not advertise support skip microphone capture. If the chosen device is unavailable, the stream continues without microphone audio.

## Upstream Moonlight downloads

These links are for official Moonlight builds. Build Moonshine from source using the instructions below.
- [Windows, macOS, and Steam Link](https://github.com/moonlight-stream/moonlight-qt/releases)
- [Snap (for Ubuntu-based Linux distros)](https://snapcraft.io/moonlight)
- [Flatpak (for other Linux distros)](https://flathub.org/apps/details/com.moonlight_stream.Moonlight)
- [AppImage](https://github.com/moonlight-stream/moonlight-qt/releases)
- [Raspberry Pi 4 and 5](https://github.com/moonlight-stream/moonlight-docs/wiki/Installing-Moonlight-Qt-on-Raspberry-Pi-4)
- [Generic ARM 32-bit and 64-bit Debian packages](https://github.com/moonlight-stream/moonlight-docs/wiki/Installing-Moonlight-Qt-on-ARM%E2%80%90based-Single-Board-Computers) (not for Raspberry Pi)
- [Experimental RISC-V Debian packages](https://github.com/moonlight-stream/moonlight-docs/wiki/Installing-Moonlight-Qt-on-RISC%E2%80%90V-Single-Board-Computers)
- [NVIDIA Jetson and Nintendo Switch (Ubuntu L4T)](https://github.com/moonlight-stream/moonlight-docs/wiki/Installing-Moonlight-Qt-on-Linux4Tegra-(L4T)-Ubuntu)

### Nightly Builds
- [Downloads](https://nightly.link/moonlight-stream/moonlight-qt/workflows/build/master)

#### Special Thanks

[![Hosted By: Cloudsmith](https://img.shields.io/badge/OSS%20hosting%20by-cloudsmith-blue?logo=cloudsmith&style=flat-square)](https://cloudsmith.com)

Hosting for Moonlight's Debian and L4T package repositories is graciously provided for free by [Cloudsmith](https://cloudsmith.com).

## Building

### Windows Build Requirements
* Qt 6.11 SDK or later (earlier versions may work but are not officially supported)
* [Visual Studio 2026](https://visualstudio.microsoft.com/downloads/) (Community edition is fine)
* Select **MSVC** option during Qt installation. MinGW is not supported.
* [7-Zip](https://www.7-zip.org/) (only if building installers for non-development PCs)
* Graphics Tools (only if running debug builds)
  * Install "Graphics Tools" in the Optional Features page of the Windows Settings app.
  * Alternatively, run `dism /online /add-capability /capabilityname:Tools.Graphics.DirectX~~~~0.0.1.0` and reboot.

### macOS Build Requirements
* Qt 6.11 SDK or later (earlier versions may work but are not officially supported)
* Xcode 15 or later (earlier versions may work but are not officially supported)
* [create-dmg](https://github.com/sindresorhus/create-dmg) (only if building DMGs for use on non-development Macs)

### Linux/Unix Build Requirements
* Qt 6 is recommended, but Qt 5.12 or later is also supported (replace `qmake6` with `qmake` when using Qt 5).
* GCC or Clang
* FFmpeg 4.0 or later
* Install the required packages:
  * Debian/Ubuntu:
    * Base Requirements: `libegl1-mesa-dev libgl1-mesa-dev libopus-dev libsdl2-dev libsdl2-ttf-dev libssl-dev libavcodec-dev libavformat-dev libswscale-dev libva-dev libvdpau-dev libxkbcommon-dev wayland-protocols libdrm-dev`
    * Qt 6 (Recommended): `qt6-base-dev qt6-declarative-dev libqt6svg6-dev qt6-wayland qml6-module-qtquick-controls qml6-module-qtquick-templates qml6-module-qtquick-layouts qml6-module-qtqml-workerscript qml6-module-qtquick-window qml6-module-qtquick`
    * Qt 5: `qtbase5-dev qt5-qmake qtdeclarative5-dev qtquickcontrols2-5-dev qml-module-qtquick-controls2 qml-module-qtquick-layouts qml-module-qtquick-window2 qml-module-qtquick2 qtwayland5`
  * RedHat/Fedora (RPM Fusion repo required):
    * Base Requirements: `openssl-devel SDL2-devel SDL2_ttf-devel ffmpeg-devel libva-devel libvdpau-devel opus-devel pulseaudio-libs-devel alsa-lib-devel libdrm-devel`
    * Qt 6 (Recommended): `qt6-qtsvg-devel qt6-qtdeclarative-devel`
    * Qt 5: `qt5-qtsvg-devel qt5-qtquickcontrols2-devel`
* Building the Vulkan renderer requires a `libplacebo-dev`/`libplacebo-devel` version of at least v7.349.0 and FFmpeg 6.1 or later.

### Steam Link Build Requirements
* [Steam Link SDK](https://github.com/ValveSoftware/steamlink-sdk) cloned on your build system
* STEAMLINK_SDK_PATH environment variable set to the Steam Link SDK path

**Steam Link Hardware Limitations**  
Moonlight builds for Steam Link are subject to hardware limitations of the Steam Link device:
* Maximum resolution: **1080p (1920x1080)**
* Maximum framerate: **60 FPS**
* Maximum video bitrate: **40 Mbps**
* **HDR streaming is not supported** on the original hardware

### Docker containers
If you want to use Docker for building, look at [this repo](https://github.com/cgutman/moonlight-packaging) containing canonical containers
for different architectures, which handle building deps and extra linking for you.

### Build Setup Steps
1. Install the latest Qt SDK (and optionally, the Qt Creator IDE) from https://www.qt.io/download
    * You can install Qt via Homebrew on macOS, but you will need to use `brew install qt --with-debug` to be able to create debug builds of Moonshine.
    * You may also use your Linux distro's package manager for the Qt SDK as long as the packages are Qt 5.12 or later.
    * This step is not required for building on Steam Link, because the Steam Link SDK includes Qt 5.14.
2. Download submodules and dependencies
    * Run `git submodule update --init --recursive` from within `moonlight-qt/`.
    * On Windows and macOS, you must also run `setup-deps.ps1` (Windows) or `setup-deps.py` (macOS).
    * Perform these steps each time you pull new changes from the Git repository.
3. Open the project in Qt Creator or build from qmake on the command line.
    * To build a binary for use on non-development machines, use the scripts in the `scripts` folder.
        * For Windows builds, use `scripts\build-arch.bat` and `scripts\generate-bundle.bat`. Execute these scripts from the root of the repository within a Qt command prompt. Ensure  7-Zip binary directory is on your `%PATH%`.
        * For macOS builds, use `scripts/generate-dmg.sh`. Execute this script from the root of the repository and ensure Qt's `bin` folder is in your `$PATH`.
        * For Steam Link builds, run `scripts/build-steamlink-app.sh` from the root of the repository.
    * To build from the command line for development use on macOS or Linux, run `qmake6 moonlight-qt.pro` then `make debug` or `make release`.
        * The final binary will be placed in `app/moonshine` on Linux or `app/Moonshine.app` on macOS.
    * To create an embedded build for a single-purpose device, use `qmake6 "CONFIG+=embedded" moonlight-qt.pro` and build normally.
        * This build will lack windowed mode, Discord/Help links, and other features that don't make sense on an embedded device.
        * For platforms with poor GPU performance, add `"CONFIG+=gpuslow"` to prefer direct KMSDRM rendering over GL/Vulkan renderers. Direct KMSDRM rendering can use dedicated YUV/RGB conversion and scaling hardware rather than slower GPU shaders for these operations.

## Contribute
1. Fork us
2. Write code
3. Send Pull Requests

Check out our [website](https://moonlight-stream.org) for project links and information.
