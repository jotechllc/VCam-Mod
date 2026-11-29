# Compatibility findings

## What this project targets

- Devices: A12 / A13 preferred for iOS 17.5.1 (for example iPhone XR–11 / SE 2).
- iOS deployment target: 15.0; build SDK: iOS 16.5.
- Jailbreak: Dopamine 3 rootless, or Dopamine RootHide when that fork is used.
- Injection targets: `SpringBoard` and `mediaserverd`.

## iOS 17.5.1

Dopamine 3 supports A12 / A13 devices on iOS 17.5.1. Use the matching package:

| Jailbreak | Install package |
|-----------|-----------------|
| Stock Dopamine 3 (rootless) | `vcam-studio-rootless.deb` |
| Dopamine RootHide | `vcam-studio-roothide.deb` |

Do not mix schemes. After install, run a Userspace Reboot and confirm both
`SpringBoard` and `mediaserverd` receive tweak injection.

## What the code actually does

The camera tweak dynamically loads Apple's private `CMCapture` framework and
hooks `BWNodeOutput emitSampleBuffer:` inside `mediaserverd`. It replaces
frames at that point with an image or decoded video frame. When present, it
also hooks still-image nodes (`BWStillImageScalerNode` /
`BWPhotoEncoderNode`) so photo capture can receive the same replacement.

The separate SpringBoard tweak provides the media picker and overlay controls.

The settings transport uses Darwin notify state so SpringBoard and
`mediaserverd` can exchange the media selection even when RootHide gives them
different filesystem views.

## Validation checklist on device

Use **View Logs** in the VCam menu after opening the built-in Camera app:

1. `mediaserverd` heartbeat is ALIVE
2. `BWNodeOutput hook: INSTALLED`
3. Camera frames are RECEIVED
4. Media selection is RECEIVED and file access is OK
5. Buffer render call is SENT and the preview shows replacement media

Apps which use a different camera path will keep the real camera feed. Treat
the built-in Camera app test as the compatibility baseline; do not claim
support for a specific third-party app until it has passed that test on the
phone.
