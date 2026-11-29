# Compatibility findings

## What this project targets

- iPhone 11: A13 / `arm64e`.
- iOS deployment target: 15.0; build SDK: iOS 16.5.
- Dopamine RootHide: package scheme `roothide`.
- Injection targets: `SpringBoard` and `mediaserverd`.

## What the code actually does

The camera tweak dynamically loads Apple's private `CMCapture` framework and
hooks `BWNodeOutput emitSampleBuffer:` inside `mediaserverd`. It replaces
frames at that point with an image or decoded video frame. The separate
SpringBoard tweak provides the media picker and overlay controls.

The settings transport uses Darwin notify state so SpringBoard and
`mediaserverd` can exchange the media selection even when RootHide gives them
different filesystem views.

## What remains unverified

No source-only review can prove this private camera hook exists or has the
same behavior on iOS 17.5.1. RootHide must also permit injection into both
required processes. Apps which use a different camera path will keep the real
camera feed. Treat the built-in Camera app test and the in-app diagnostic log
as the compatibility test; do not claim support for a specific third-party
app until it has passed that test on the phone.
