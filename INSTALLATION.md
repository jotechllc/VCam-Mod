# Installation and rollback

## Install on Dopamine RootHide

1. Build or download `vcam-studio-roothide.deb` as described in
   [BUILDING.md](BUILDING.md).
2. Transfer it to the iPhone and open it in Sileo.
3. Review the package identity: `com.projectdiy.vcamstudio`.
4. Install, then run a **Userspace Reboot** from Dopamine.
5. In the RootHide app, enable tweak injection for the processes required by
   your RootHide setup. This project requires injection into `SpringBoard`
   for its controls and `mediaserverd` for its camera-frame hook.
6. Open Camera, then press Volume Up and Volume Down together. Import a photo
   or video, enable replacement, and use **View Logs** to confirm injection,
   camera frames, and a replacement render.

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
