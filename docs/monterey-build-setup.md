# Building on Apple Silicon with a Monterey VM

This guide describes a setup verified on an Apple Silicon Mac with a macOS 12.6.1 ARM virtual machine (UTM using Apple Virtualization), Xcode 13.2.1, Rosetta 2, and the patched Swift toolchains below. The host edits the source and connects to the VM over SSH. It builds without an Apple developer account and produces an ad-hoc-signed IPA for jailbroken devices; it does not produce an App Store build. The VM needs enough disk space for Xcode, the toolchains, source snapshots and build products. The tested VM had 4 vCPUs, 6 GB RAM and a 100 GB disk.

## Prepare the VM

1. Install macOS Monterey in a VM and enable Remote Login. Configure key-based SSH on the host and verify that the VM is reachable using an SSH alias. See [UTM documentation](https://docs.getutm.app/) for VM setup and Apple's downloads for Monterey and Xcode. The observed VM used macOS 12.6.1; other Monterey versions have not been verified here.
2. Install Rosetta inside the VM: `softwareupdate --install-rosetta --agree-to-license`.
3. Install Xcode **13.2.1** as `/Applications/Xcode.app` from [Apple Developer Downloads](https://developer.apple.com/download/all/?q=Xcode%2013.2.1), then run:

   ```sh
   sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer
   sudo xcodebuild -license accept
   sudo xcodebuild -runFirstLaunch
   ```

4. Install both **patched** toolchains from the legacy Swift project. The Swift 5.6.3 compiler and Swift 5.1.5 runtime are both needed; ordinary upstream Swift releases are not substitutes.
   - [Swift 5.6.3 for iOS 6](https://github.com/j-w-i/Swift-5.6.3-for-iOS-6), [installer](https://github.com/j-w-i/Swift-5.6.3-for-iOS-6/releases/download/0.0.2/swift-5.6.3-ios6.pkg)
   - [Swift 5.1.5 for iOS 6 releases](https://github.com/j-w-i/Swift-5.1.5-for-iOS-6/releases); the setup tested here used the [prepatched installer](https://drive.google.com/uc?export=download&id=1BulbeT8uqK9GXg_GMlq-HkyetNs-FfOj).

   Install the downloaded packages using macOS Installer or `sudo installer -pkg <package-path> -target /`. They should create `/Library/Developer/Toolchains/swift-5.6.3-RELEASE.xctoolchain` and `/Library/Developer/Toolchains/swift-5.1.5-RELEASE.xctoolchain`.

5. The tested 5.6.3 installer needed a local Swift library RPATH added to `swift-driver`. Check first and add it only if absent:

   ```sh
   TC56=/Library/Developer/Toolchains/swift-5.6.3-RELEASE.xctoolchain
   otool -l "$TC56/usr/bin/swift-driver" | grep -A2 LC_RPATH
   # Only if $TC56/usr/lib/swift/macosx is missing:
   sudo install_name_tool -add_rpath "$TC56/usr/lib/swift/macosx" "$TC56/usr/bin/swift-driver"
   ```

6. Verify toolchain discovery by full identifier and inspect the runtime architecture:

   ```sh
   xcodebuild -version
   xcrun --toolchain org.swift.563202208261a swiftc --version
   xcrun --toolchain org.swift.515120200323a swiftc --version
   lipo -info /Library/Developer/Toolchains/swift-5.1.5-RELEASE.xctoolchain/usr/lib/swift/iphoneos/libswiftCore.dylib
   ```

   The tested compilers report `5.6.3-dev` and `5.1.5-dev`; `libswiftCore` contains `armv7 armv7s arm64`. Do not test by invoking `swift-driver` directly: it reports an invalid driver name.

## Build and device test

Follow [build-workflow.md](build-workflow.md) for SSH configuration, the build and IPA transfer. The verified automated pipeline currently targets iOS 8/9 and ARMv7. A successful build, archive inspection and signature verification do not prove compatibility on a device: installation, launch and representative playback must be tested separately on each target OS and architecture.

See the [upstream build discussion](https://github.com/RousseAddict/jellyold/issues/7) for additional context on the legacy build process.
