# Installation and rollback

## Prerequisites (iOS 17.5.1)

1. An A12 or A13 device on iOS 17.5.1 (for example iPhone 11).
2. A working Dopamine 3 jailbreak (rootless) or Dopamine RootHide.
3. Sileo available after jailbreak.
4. The package that matches your jailbreak scheme (see below).

## Install on stock Dopamine 3 (rootless)

1. Build or download `vcam-studio-rootless.deb` as described in
   [BUILDING.md](BUILDING.md).
2. Transfer it to the iPhone and open it in Sileo.
3. Review the package identity: `com.projectdiy.vcamstudio`.
4. Install, then run a **Userspace Reboot** from Dopamine.
5. Open Camera, then press Volume Up and Volume Down together. Import a photo
   or video, enable replacement, and use **View Logs** to confirm injection,
   camera frames, and a replacement render.

## Install on Dopamine RootHide

1. Build or download `vcam-studio-roothide.deb`.
2. Transfer it to the iPhone and open it in Sileo.
3. Install, then run a **Userspace Reboot** from Dopamine.
4. In the RootHide app, enable tweak injection for `SpringBoard` and
   `mediaserverd`.
5. Open Camera and use Volume Up + Volume Down to open VCam Studio.

The selected video is muted. Imported videos are optimized to a compatible
30 FPS stream and can loop. The floating button is deliberately hidden until
enabled from the menu. Tap it to open quick controls; long press it to reopen
the full menu.

## Rollback

1. Disable replacement from the VCam Studio menu, if the overlay still opens.
2. Remove `VCam Studio` / `com.projectdiy.vcamstudio` in Sileo.
3. Run a Userspace Reboot.
4. If Sileo is unavailable, boot Dopamine without tweaks, remove the package
   from Sileo, and run a Userspace Reboot.

Removing the package does not remove imported media or settings. If needed,
remove `/var/mobile/Media/VCam` manually from a RootHide-aware file manager
after uninstalling. Do not remove unrelated jailbreak files.
