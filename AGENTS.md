# Instructions for contributors and coding agents

Jellyold is a Jellyfin client for legacy iOS devices. Preserve compatibility with the project's supported iOS versions and ARMv7 hardware when making changes.

## Before making changes

- Inspect the relevant implementation and build configuration. Keep changes focused and avoid unrelated refactoring.
- Read [README.md](README.md) and the relevant documentation in `docs/`, especially [the Monterey VM setup](docs/monterey-build-setup.md), [the build workflow](docs/build-workflow.md), and [compatibility testing](docs/compatibility-testing.md) for build-related work.
- Distinguish documented results from assumptions, and update the documentation when new requirements, compatibility issues, or verified results are discovered.

## Compatibility and builds

- Preserve the existing `IOS6_TARGET` and `IOS8_TARGET` conditional compilation paths. Avoid SwiftUI and APIs unavailable on the iOS versions targeted by each path.
- Use the patched Swift 5.6.3 compiler and patched Swift 5.1.5 runtime described in the build documentation. Do not replace them with standard releases or change toolchains without verifying compatibility.
- Keep separate DerivedData directories for different build targets and architectures. Do not remove runtime replacement, version patching, signing, or packaging steps without understanding their purpose and testing the impact.
- The documented Apple Silicon workflow runs the build inside a Monterey VM; do not assume the host's Xcode can produce a compatible legacy app. Other build environments may differ.
- Report compilation, linking, package and signature checks, and tests on physical devices separately. A successful build or simulator run alone does not establish compatibility with a legacy device.

## Repository hygiene

- Keep machine-specific configuration in ignored local files or environment variables. Do not commit credentials, private hostnames, IP addresses, or user-specific absolute paths.
- Do not commit generated IPA files or build caches unless explicitly required by the project's existing conventions.
