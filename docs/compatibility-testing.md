# Compatibility testing on the Monterey VM

The project has two compile-time variants: `IOS6_TARGET` for iOS 6/7 and `IOS8_TARGET` for iOS 8/9. A build result alone does not establish that the app can be installed or run on any of those releases. Simulator runtimes on the tested Xcode 13.2.1 VM only include iOS 15.2; they cannot test iOS 6–9, and simulator binaries use a different platform from device IPAs.

## Build checks

The test builds use separate DerivedData directories for each variant and architecture. From the `jellyold/` directory on the VM, a single configuration can be reproduced with:

```sh
# Example: iOS 6/7 code path, armv7
xcodebuild -project jellyold.xcodeproj -scheme jellyold -sdk iphoneos \
  -configuration Debug -derivedDataPath "$HOME/Library/Caches/jellyold-test-ios6-armv7" \
  -toolchain org.swift.563202208261a \
  ARCHS=armv7 ONLY_ACTIVE_ARCH=NO IPHONEOS_DEPLOYMENT_TARGET=7.0 \
  OTHER_SWIFT_FLAGS='-D IOS6_TARGET' CODE_SIGN_IDENTITY='' \
  CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO
```

To test the iOS 8/9 code path, set the flag to `IOS8_TARGET`, the deployment target to `8.0`, and use a different DerivedData path. `ARCHS` can be set independently for each architecture. These commands compile and link; the iOS 6/7 variant still needs runtime replacement, version patching, signing and packaging. The [upstream build discussion](https://github.com/RousseAddict/jellyold/issues/7) provides additional context. In particular, its Mach-O and plist versions must be patched to 6.0 for an iOS 6 device.

The bundled curl, OpenSSL and WebRTC binaries each advertise `armv7` and `arm64`; they have no separately labelled `armv7s` slice. Whether a target can link must be tested separately. The patched 5.1.5 `libswiftCore` has `armv7`, `armv7s` and `arm64` slices; this does not establish the architectures of every bundled runtime library.

## Results from 15 December 2026

| Code path | Architecture | Compilation and linking | Package / static checks | Device test |
|---|---|---|---|---|
| iOS 6/7 | armv7 | Passed | Experimental dev IPA; signature and 356 Swift imports checked | Not yet tested |
| iOS 6/7 | armv7s | Failed: curl and OpenSSL archives lack armv7s slices, causing linker errors | Not produced | Not tested |
| iOS 6/7 | arm64 | Passed (deployment target 7.0) | Not packaged | Not tested |
| iOS 8/9 | armv7 | Passed | Dev and prod IPAs; signature and 354 Swift imports checked on the initial build | iPad 3, iOS 8.4.1: login and video with audio and subtitles passed; automated dev build also reported working |
| iOS 8/9 | armv7s | Failed: curl and OpenSSL archives lack armv7s slices, causing linker errors | Not produced | Not tested |
| iOS 8/9 | arm64 | Passed | Experimental dev IPA; signature and 345 Swift imports checked | Not yet tested |

Both experimental IPAs were packaged manually using the reference post-processing steps; the repeatable build wrapper currently produces only the iOS 8/9 armv7 variant. The Swift symbol comparison is a static check of executable imports against exports in the packaged runtime; it cannot detect every runtime or OS API compatibility issue. The iOS 6/7 IPA has minimum version 6.0; the iOS 8/9 IPA has minimum version 8.0. Both experimental artifacts use the same dev bundle identifier and may replace one another if installed on the same device.

## Device testing plan

Ask maintainers or testers with jailbroken devices to test the **exact IPA produced by this workflow**, identify the device and OS version, and report installation, first launch, server login, library browsing, video playback, audio, subtitles and seeking. Collect crash logs for a failure. The `dev` bundle identifier avoids a direct collision with the normal package, but uses separate app data; confirm how the tester installs the package and whether AppSync is present.

Useful coverage would include an iOS 6 ARMv7 device, an iOS 7 device, and iOS 9 devices on 32-bit and 64-bit hardware where available. Prioritize combinations maintainers actually support. Hardware tests establish behavior only for the tested device, OS, IPA and scenario; compile and static checks complement them rather than replacing them.
