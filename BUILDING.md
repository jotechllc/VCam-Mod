# Building VCam Studio

VCam Studio builds as a Theos tweak package. The automated workflow is the
supported build path because it uses macOS, `roothide/theos`, the iOS SDKs,
`ldid`, and `dpkg`.

## RootHide package

1. Push this project to a repository you control.
2. In GitHub Actions, run **Build VCam DEB packages**.
3. Download the `vcam-studio-deb-packages` artifact.
4. Use only `vcam-studio-roothide.deb` on an iPhone 11 using Dopamine
   RootHide.

The workflow builds both RootHide and ordinary rootless packages. They are
different package schemes. Do not install the rootless package in RootHide.

## Local macOS build

Install the RootHide Theos fork and a current iOS SDK, then run:

```sh
make clean
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide
```

The resulting `.deb` is placed in `packages/`. Confirm its architecture and
control metadata before transferring it to a phone:

```sh
dpkg-deb -I packages/*.deb
```

## Build acceptance checks

- The package architecture must support the iPhone 11's `arm64e` CPU.
- `dpkg-deb -I` must report `com.projectdiy.vcamstudio` and version `0.2.1`.
- Rootless builds should report architecture `iphoneos-arm64`.
- RootHide builds should report architecture `iphoneos-arm64e`.
- Install only the package that matches the jailbreak scheme on the phone.
- Test the package only after a backup and with a userspace reboot available.
