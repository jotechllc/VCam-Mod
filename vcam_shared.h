#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const VCamPreferenceDomain;
FOUNDATION_EXPORT NSString * const VCamMediaPathKey;
FOUNDATION_EXPORT NSString * const VCamMediaTypeKey;
FOUNDATION_EXPORT NSString * const VCamEnabledKey;
FOUNDATION_EXPORT NSString * const VCamOffsetXKey;
FOUNDATION_EXPORT NSString * const VCamOffsetYKey;
FOUNDATION_EXPORT NSString * const VCamRotationKey;
FOUNDATION_EXPORT NSString * const VCamZoomKey;
FOUNDATION_EXPORT NSString * const VCamVideoPausedKey;
FOUNDATION_EXPORT NSString * const VCamMirroredKey;
FOUNDATION_EXPORT NSString * const VCamLoopVideoKey;
FOUNDATION_EXPORT NSString * const VCamCameraTargetKey; // both | front | back
FOUNDATION_EXPORT NSString * const VCamFillModeKey;     // fill | fit
FOUNDATION_EXPORT NSString * const VCamBrightnessKey;
FOUNDATION_EXPORT NSString * const VCamContrastKey;
FOUNDATION_EXPORT NSString * const VCamSaturationKey;
FOUNDATION_EXPORT NSString * const VCamChromaEnabledKey;
FOUNDATION_EXPORT NSString * const VCamChromaColorKey;      // green | blue
FOUNDATION_EXPORT NSString * const VCamChromaSimilarityKey; // 0.05 ... 0.60
FOUNDATION_EXPORT NSString * const VCamChromaSmoothnessKey; // 0.01 ... 0.40
FOUNDATION_EXPORT NSString * const VCamControlOpacityKey;   // 0.20 ... 1.0
FOUNDATION_EXPORT NSString * const VCamRuntimeVersion;

FOUNDATION_EXPORT id _Nullable VCamCopySetting(NSString *key);
FOUNDATION_EXPORT void VCamSetSetting(NSString *key, id _Nullable value);
/// Darwin-only publish for high-frequency controls (joystick/zoom). No disk I/O.
FOUNDATION_EXPORT void VCamSetSettingLive(NSString *key, id _Nullable value);
/// Pack OffsetX/OffsetY into one notify state — safe for every touch event.
FOUNDATION_EXPORT void VCamPublishLiveOffsets(CGFloat offsetX, CGFloat offsetY);
FOUNDATION_EXPORT BOOL VCamReadLiveOffsets(CGFloat *offsetXOut, CGFloat *offsetYOut);
FOUNDATION_EXPORT void VCamRepublishAllSettings(void);
FOUNDATION_EXPORT NSString *VCamMediaDirectory(void);
FOUNDATION_EXPORT NSString * _Nullable VCamEnsureMediaDirectory(NSError * _Nullable * _Nullable error);

// Runtime status is published by mediaserverd through Darwin notify (cross-sandbox), with a plist as supplemental detail.
FOUNDATION_EXPORT NSDictionary *VCamCopyRuntimeStatus(void);
FOUNDATION_EXPORT void VCamSetRuntimeStatus(NSString *key, id _Nullable value);
FOUNDATION_EXPORT void VCamResetRuntimeStatus(void);

NS_ASSUME_NONNULL_END
