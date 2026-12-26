# Easy Scanner — iOS app

The [Android app](../android/README.md) ported to the iPhone and iPad in
SwiftUI: a one-camera laser line scanner with the phone's camera, a line laser
rigidly mounted to it and a printed ChArUco board as the world anchor. It runs
the same Rust engine, built for iOS against OpenCV's framework, and speaks the
same [hosted](../docs/HOSTED.md) and [stream](../docs/STREAM.md) protocols.

**Status: scanning on a real iPhone has not been verified yet.** CI builds the
app, tests it in the simulator (which has no camera and no engine: the screens
run on a synthetic demo) and builds the unsigned IPA. Treat every measurement
as unproven until it has been checked on your phone.

It needs iOS or iPadOS 27 or newer. The hardware is the same as for Android
([Required setup](../README.md#required-setup)); the phone clamp in `cad/` was
drawn for an Android phone, so measure yours first.

## Install with SideInstaller

The releases are unsigned IPAs: they are signed on your phone with your own
Apple account, by [SideInstaller](https://github.com/FrizzleM/SideInstaller)
(or SideStore, AltStore).

1. Set up SideInstaller as its README describes (it is not part of this
   project; take it only from its official sources). You need Developer Mode
   on and an Apple account.
2. In SideInstaller, open **Sources**, tap **Add** and paste

   ```
   https://raw.githubusercontent.com/maggo1404/easyscanner/main/ios/altsource.json
   ```

3. Tap **Easy Scanner** and **Install**. The source lists the app from its
   first release on; before that SideInstaller shows none, and AltStore and
   SideStore refuse the source.
4. The first time, trust your Apple account in **Settings › General › VPN &
   Device Management**.
5. On the first launch allow the camera, motion data and, for hosted mode or an
   engine on a PC, the local network.

With a free Apple account a signature lasts seven days and the number of
sideloaded apps is limited; refresh the app with the installer you used. You can also download
`EasyScanner.ipa` from a release `ios-v<version>` under
[Releases](https://github.com/maggo1404/easyscanner/releases) and open it in
the installer.

Scans, recordings and captures are in the app's folder, which the Files app
shows and a computer sees over USB.

## Build it yourself

You need a Mac with Xcode 27 and Rust.

```bash
ios/scripts/build-native.sh   # OpenCV's iOS framework and the engine, for a device (arm64)
open ios/EasyScanner.xcodeproj
```

- **Simulator**: no native libraries needed. The app runs a synthetic demo.
- **Device**: run `build-native.sh` first, pick your team under *Signing &
  Capabilities* (and your own bundle id if the given one is taken).
- **Unsigned IPA**: `ios/scripts/build-ipa.sh` builds `ios/build/EasyScanner.ipa`.

Tests: `xcodebuild test -project ios/EasyScanner.xcodeproj -scheme EasyScanner
-destination 'platform=iOS Simulator,name=<an iPhone>'`. The unit tests read the
golden stream messages from the Android app's test resources; the UI tests keep
a screenshot of every screen, started with `-ui-demo -ui-screen <name>`.
`python3 -m unittest discover -s ios/scripts` tests the listing script.

## Releases

Publish a release on GitHub with a new tag `ios-v<version>` (`v<version>` works
too), up to three numbers. That starts the **ios-release** workflow: it builds
the IPA with that version and the run number as the build number, attaches
`EasyScanner.ipa` to the release, and lists it in
[`altsource.json`](altsource.json) on the default branch with a commit by
`github-actions[bot]` (`scripts/update-altsource.py`). The default branch must
accept that push; if only the listing failed, use **Re-run failed jobs** on that
run.

The workflow can also be run from Actions with a version: it fills the release
of that version, or makes one if there is none.

A version below 1.0 is a beta: the workflow marks it as a pre-release and puts
`release-notes/<version>.md`, if there is one, above the release's text.

## Structure

```
EasyScanner.xcodeproj/   folders are synchronized: a new file joins its target by itself
EasyScanner/
  App/       the app's entry and navigation
  UI/        SwiftUI screens
  Scan/      the guided scan, settings, the scan library
  Engine/    the on-phone engine (the C API of android/core/ios) and its results
  Camera/    AVFoundation capture, VideoToolbox film, CoreMotion
  Hosted/    hosted mode: HTTP API, recording, streaming
  Stream/    easyscanner.stream.v1 and the engine on a PC
  Capture/   device captures, film and IMU files, clock exchange
  Support/   JSON, sockets, files, clock
  Resources/ Info.plist, assets, string catalogs
EasyScannerCore/         module map over android/core/ios/include/easyscanner.h
EasyScannerTests/        unit tests
EasyScannerUITests/      screenshot tests
scripts/                 native build, IPA, source listing
altsource.json           the SideInstaller / SideStore source
```

## Where iOS differs from Android, and why

- **Focus** is a lens position from 0 to 1: iOS gives no distance. The engine
  and the file formats get diopters as a stand-in
  (`(1 − position) × 10`), which tells one focus from another and no more.
- **Rolling shutter**: iOS does not give the sensor's readout time, so frame
  records have `skew_ns: null` and the engine does not correct for it.
- **Clocks**: the camera and CoreMotion are both on the host clock, so
  `timestamp_source` is `realtime` and `boot_minus_mono_ns` is 0.
- **Cameras** are the back wide, ultra-wide and telephoto cameras.
- **Files** are in the app's own folder (Files app), not in `Download/`.
- **Hosted mode** needs the app open: iOS suspends an app in the background.
- **Installing** needs signing with an Apple account (above); there is no
  equivalent of installing an APK.
