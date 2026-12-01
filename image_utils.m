#import "image_utils.h"
#import "vcam_shared.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <CoreMedia/CoreMedia.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import <ImageIO/ImageIO.h>
#import <errno.h>
#import <fcntl.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

// Shared with the SpringBoard menu through settings.plist.
typedef NS_ENUM(NSUInteger, VCamMode) {
    VCamModeNone = 0,
    VCamModeImage,
    VCamModeVideo
};

static NSObject *sLock = nil;
static dispatch_once_t sLockOnce;
static CIContext *sRenderContext = nil;
static CGColorSpaceRef sRenderColorSpace = NULL;
static UIImage *sReplacementImage = nil;
static AVURLAsset *sVideoAsset = nil;
static AVAssetReader *sAssetReader = nil;
static AVAssetReaderTrackOutput *sAssetReaderOutput = nil;
static NSString *sVideoPath = nil;
static CVPixelBufferRef sCurrentVideoBuffer = NULL;
static CGAffineTransform sVideoPreferredTransform = {1, 0, 0, 1, 0, 0};
static VCamMode sCurrentMode = VCamModeNone;
static BOOL sEnabled = NO;
static CGFloat sOffsetX = 0.0;
static CGFloat sOffsetY = 0.0;
static CGFloat sZoom = 1.0;
static NSInteger sRotation = 0;
static BOOL sMirrored = NO;
static BOOL sFillMode = YES; // YES = aspect fill, NO = aspect fit
static NSString *sCameraTarget = nil; // both | front | back
static CGFloat sBrightness = 0.0;
static CGFloat sContrast = 1.0;
static CGFloat sSaturation = 1.0;
static BOOL sChromaEnabled = NO;
static NSString *sChromaColor = nil; // green | blue
static CGFloat sChromaSimilarity = 0.28;
static CGFloat sChromaSmoothness = 0.08;
static NSUInteger sRefreshTicks = 0;
static NSUInteger sLoadGeneration = 0;
static BOOL sHasReadSettings = NO;
static BOOL sIsLoading = NO;
static NSString *sRequestedPath = nil;
static NSString *sLoadedPath = nil;
static BOOL sHasLoggedFirstRender = NO;
static dispatch_queue_t sVideoFrameQueue = nil;
static dispatch_source_t sVideoFrameTimer = nil;
static BOOL sHasLoggedFirstVideoFrame = NO;
static CFTimeInterval sNextLoadRetryTime = 0.0;
static NSUInteger sLoadFailureCount = 0;
static CFTimeInterval sLastCameraFrameAt = 0.0;
static BOOL sVideoPlaybackPausedByUser = NO;
static BOOL sVideoPausedForCameraIdle = NO;

static void VCamEnsureState(void) {
    dispatch_once(&sLockOnce, ^{
        sLock = [[NSObject alloc] init];
        sRenderContext = [CIContext contextWithOptions:@{
            kCIContextUseSoftwareRenderer: @NO,
            kCIContextCacheIntermediates: @NO
        }];
        sRenderColorSpace = CGColorSpaceCreateDeviceRGB();
        dispatch_queue_attr_t videoQueueAttributes = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        sVideoFrameQueue = dispatch_queue_create("com.tinysweet.vcam.video-frame-pump", videoQueueAttributes);
    });
}

static CGFloat VCamNumber(id value, CGFloat fallback) {
    return [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : fallback;
}

static void VCamStopVideoFramePumpLocked(void);
static void VCamStopVideoPlaybackLocked(void);
static BOOL VCamOpenAssetReaderLocked(NSError **errorOut);

static void VCamStopVideoFramePumpLocked(void) {
    if (sVideoFrameTimer) {
        dispatch_source_cancel(sVideoFrameTimer);
        sVideoFrameTimer = nil;
    }
}

static BOOL VCamOpenAssetReaderLocked(NSError **errorOut) {
    if (errorOut) *errorOut = nil;
    if (sAssetReader) {
        [sAssetReader cancelReading];
        sAssetReader = nil;
        sAssetReaderOutput = nil;
    }
    if (!sVideoAsset) return NO;

    NSArray<AVAssetTrack *> *tracks = [sVideoAsset tracksWithMediaType:AVMediaTypeVideo];
    AVAssetTrack *track = tracks.firstObject;
    if (!track) {
        if (errorOut) *errorOut = [NSError errorWithDomain:@"VCam" code:1 userInfo:@{NSLocalizedDescriptionKey: @"No video track"}];
        return NO;
    }

    NSError *readerError = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:sVideoAsset error:&readerError];
    if (!reader || readerError) {
        if (errorOut) *errorOut = readerError;
        return NO;
    }

    NSDictionary *settings = @{
        (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}
    };
    AVAssetReaderTrackOutput *output = [[AVAssetReaderTrackOutput alloc] initWithTrack:track outputSettings:settings];
    output.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:output]) {
        if (errorOut) *errorOut = [NSError errorWithDomain:@"VCam" code:2 userInfo:@{NSLocalizedDescriptionKey: @"Cannot attach video track output"}];
        return NO;
    }
    [reader addOutput:output];
    if (![reader startReading]) {
        if (errorOut) *errorOut = reader.error ?: [NSError errorWithDomain:@"VCam" code:3 userInfo:@{NSLocalizedDescriptionKey: @"AssetReader failed to start"}];
        return NO;
    }

    sAssetReader = reader;
    sAssetReaderOutput = output;
    sVideoPreferredTransform = track.preferredTransform;
    return YES;
}

// AVAssetReader works inside mediaserverd. AVPlayer often never emits frames
// there because no display layer is attached in the camera daemon.
static void VCamStartVideoFramePumpLocked(void) {
    if (sVideoFrameTimer || !sVideoAsset || !sEnabled) return;
    if ([VCamCopySetting(VCamVideoPausedKey) boolValue]) return;

    NSError *readerError = nil;
    if (!sAssetReader && !VCamOpenAssetReaderLocked(&readerError)) {
        VCamSetRuntimeStatus(@"videoFramePump", @"reader-open-failed");
        VCamSetRuntimeStatus(@"videoPlayerError", readerError.localizedDescription ?: @"Could not open AVAssetReader");
        return;
    }

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, sVideoFrameQueue);
    if (!timer) return;
    sVideoFrameTimer = timer;
    VCamSetRuntimeStatus(@"videoFramePump", @"starting");
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, 0),
                              NSEC_PER_SEC / 30,
                              2 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        @autoreleasepool {
            @synchronized (sLock) {
                if (sCurrentMode != VCamModeVideo || !sEnabled || !sVideoAsset) return;
                if (sLastCameraFrameAt > 0.0 && CACurrentMediaTime() - sLastCameraFrameAt > 2.0) {
                    sVideoPausedForCameraIdle = YES;
                    sHasLoggedFirstVideoFrame = NO;
                    VCamStopVideoFramePumpLocked();
                    VCamSetRuntimeStatus(@"videoFramePump", @"paused-camera-idle");
                    return;
                }
                if (sVideoPlaybackPausedByUser) return;

                if (!sAssetReader || sAssetReader.status != AVAssetReaderStatusReading) {
                    BOOL shouldLoop = !VCamCopySetting(VCamLoopVideoKey) || [VCamCopySetting(VCamLoopVideoKey) boolValue];
                    if (sAssetReader.status == AVAssetReaderStatusCompleted && shouldLoop) {
                        NSError *restartError = nil;
                        if (!VCamOpenAssetReaderLocked(&restartError)) {
                            VCamSetRuntimeStatus(@"videoFramePump", @"loop-restart-failed");
                            VCamSetRuntimeStatus(@"videoPlayerError", restartError.localizedDescription ?: @"Loop restart failed");
                            return;
                        }
                    } else if (sAssetReader.status == AVAssetReaderStatusCompleted) {
                        VCamSetRuntimeStatus(@"videoFramePump", @"finished");
                        return;
                    } else if (sAssetReader.status == AVAssetReaderStatusFailed) {
                        VCamSetRuntimeStatus(@"videoFramePump", @"reader-failed");
                        VCamSetRuntimeStatus(@"videoPlayerError", sAssetReader.error.localizedDescription ?: @"AVAssetReader failed");
                        VCamSetRuntimeStatus(@"mediaState", @"video-player-failed");
                        return;
                    } else {
                        return;
                    }
                }

                CMSampleBufferRef sample = [sAssetReaderOutput copyNextSampleBuffer];
                if (!sample) return;
                CVPixelBufferRef imageBuffer = CMSampleBufferGetImageBuffer(sample);
                if (imageBuffer) {
                    CVPixelBufferRetain(imageBuffer);
                    CVPixelBufferRef previous = sCurrentVideoBuffer;
                    sCurrentVideoBuffer = imageBuffer;
                    if (previous) CVPixelBufferRelease(previous);
                    if (!sHasLoggedFirstVideoFrame) {
                        sHasLoggedFirstVideoFrame = YES;
                        VCamSetRuntimeStatus(@"videoFramePump", @"active");
                        VCamSetRuntimeStatus(@"videoFrameSize",
                            [NSString stringWithFormat:@"%zux%zu",
                             CVPixelBufferGetWidth(imageBuffer),
                             CVPixelBufferGetHeight(imageBuffer)]);
                        VCamSetRuntimeStatus(@"videoPlayerError", nil);
                    }
                }
                CFRelease(sample);
            }
        }
    });
    dispatch_resume(timer);
}

static void VCamStopVideoPlaybackLocked(void) {
    VCamStopVideoFramePumpLocked();
    if (sAssetReader) {
        [sAssetReader cancelReading];
        sAssetReader = nil;
    }
    sAssetReaderOutput = nil;
    sVideoAsset = nil;
    sVideoPath = nil;
    if (sCurrentVideoBuffer) {
        CVPixelBufferRelease(sCurrentVideoBuffer);
        sCurrentVideoBuffer = NULL;
    }
    sVideoPreferredTransform = CGAffineTransformIdentity;
    sHasLoggedFirstVideoFrame = NO;
    sVideoPlaybackPausedByUser = NO;
    sVideoPausedForCameraIdle = NO;
    VCamSetRuntimeStatus(@"videoFramePump", @"stopped");
}

static BOOL VCamDecodeImage(NSString *path, UIImage **imageOut) {
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageSourceRef imageSource = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!imageSource) {
        VCamSetRuntimeStatus(@"mediaState", @"image-open-failed");
        VCamSetRuntimeStatus(@"mediaDetail", @"ImageIO could not open the selected photo from the shared media folder");
        return NO;
    }

    NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(imageSource, 0, NULL));
    NSUInteger width = [properties[(NSString *)kCGImagePropertyPixelWidth] unsignedIntegerValue];
    NSUInteger height = [properties[(NSString *)kCGImagePropertyPixelHeight] unsignedIntegerValue];
    NSUInteger maxDimension = MAX(width, height);
    if (maxDimension == 0) maxDimension = 32768;

    NSDictionary *options = @{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(maxDimension),
        (__bridge NSString *)kCGImageSourceShouldCache: @YES,
        (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES
    };
    CGImageRef imageRef = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, (__bridge CFDictionaryRef)options);
    CFRelease(imageSource);
    if (!imageRef) {
        VCamSetRuntimeStatus(@"mediaState", @"image-decode-failed");
        VCamSetRuntimeStatus(@"mediaDetail", @"ImageIO could not decode the selected photo at its original pixel dimensions");
        return NO;
    }

    size_t decodedWidth = CGImageGetWidth(imageRef);
    size_t decodedHeight = CGImageGetHeight(imageRef);
    UIImage *image = [UIImage imageWithCGImage:imageRef scale:1.0 orientation:UIImageOrientationUp];
    CGImageRelease(imageRef);
    if (imageOut) *imageOut = image;

    VCamSetRuntimeStatus(@"mediaState", @"loaded-image");
    VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"Photo decoded (%zux%zu, original pixel dimensions)", decodedWidth, decodedHeight]);
    return YES;
}

static BOOL VCamPrepareVideo(NSString *path,
                             AVURLAsset **assetOut,
                             CGAffineTransform *preferredTransformOut) {
    if (assetOut) *assetOut = nil;
    if (preferredTransformOut) *preferredTransformOut = CGAffineTransformIdentity;

    NSURL *url = [NSURL fileURLWithPath:path];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @YES }];
    NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
    AVAssetTrack *videoTrack = tracks.firstObject;
    if (!videoTrack) {
        VCamSetRuntimeStatus(@"mediaState", @"video-track-missing");
        VCamSetRuntimeStatus(@"mediaDetail", @"The selected file contains no readable video track");
        return NO;
    }

    if (assetOut) *assetOut = asset;
    if (preferredTransformOut) *preferredTransformOut = videoTrack.preferredTransform;

    VCamSetRuntimeStatus(@"mediaState", @"loaded-video");
    VCamSetRuntimeStatus(@"mediaDetail", @"Video opened with AVAssetReader for mediaserverd-safe playback");
    return YES;
}

static BOOL VCamOpenSelectedMediaForRead(NSString *path) {
    if (path.length == 0) {
        VCamSetRuntimeStatus(@"mediaFileAccess", @"failed");
        VCamSetRuntimeStatus(@"mediaState", @"file-not-readable");
        VCamSetRuntimeStatus(@"mediaDetail", @"The selected media path is empty");
        return NO;
    }

    // Media lives under /var/mobile/Media/VCam/Media so SpringBoard and
    // mediaserverd share the same path under RootHide.
    errno = 0;
    int descriptor = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (descriptor < 0) {
        int savedErrno = errno;
        VCamSetRuntimeStatus(@"mediaFileAccess", @"failed");
        VCamSetRuntimeStatus(@"mediaFileOpenErrno", @(savedErrno));
        VCamSetRuntimeStatus(@"mediaState", @"file-not-readable");
        VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"open() failed (errno %d: %s); path %@", savedErrno, strerror(savedErrno), path]);
        return NO;
    }

    struct stat fileInfo;
    BOOL regularFile = fstat(descriptor, &fileInfo) == 0 && S_ISREG(fileInfo.st_mode);
    int statErrno = errno;
    close(descriptor);
    if (!regularFile) {
        VCamSetRuntimeStatus(@"mediaFileAccess", @"failed");
        VCamSetRuntimeStatus(@"mediaState", @"invalid-file");
        VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"The selected path is not a regular file (errno %d: %s)", statErrno, strerror(statErrno)]);
        return NO;
    }

    VCamSetRuntimeStatus(@"mediaFileAccess", @"readable");
    VCamSetRuntimeStatus(@"mediaFileOpenErrno", @0);
    VCamSetRuntimeStatus(@"mediaFileSize", @((unsigned long long)fileInfo.st_size));
    VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"File readable by mediaserverd (%llu bytes)", (unsigned long long)fileInfo.st_size]);
    return YES;
}

static BOOL VCamDecodeMedia(NSString *path,
                            UIImage **imageOut,
                            AVURLAsset **assetOut,
                            CGAffineTransform *preferredTransformOut) {
    if (imageOut) *imageOut = nil;
    if (assetOut) *assetOut = nil;
    if (preferredTransformOut) *preferredTransformOut = CGAffineTransformIdentity;

    if (!VCamOpenSelectedMediaForRead(path)) return NO;

    NSString *extension = path.pathExtension.lowercaseString;
    NSSet *videoExtensions = [NSSet setWithArray:@[@"mp4", @"mov", @"m4v", @"3gp", @"3g2", @"avi", @"mts", @"m2ts", @"qt"]];
    NSString *mediaType = VCamCopySetting(VCamMediaTypeKey);
    if ([mediaType isEqualToString:@"video"] || [videoExtensions containsObject:extension]) {
        return VCamPrepareVideo(path, assetOut, preferredTransformOut);
    }
    return VCamDecodeImage(path, imageOut);
}

void loadReplacementMedia(void) {
    VCamEnsureState();

    NSString *newPath = nil;
    NSUInteger generation = 0;
    BOOL shouldStartLoad = NO;

    @synchronized (sLock) {
        sLastCameraFrameAt = CACurrentMediaTime();
        sRefreshTicks++;
        // Transform + enable/path must refresh every frame so RootHide disk
        // settings and joystick motion apply immediately.
        BOOL heavyRefresh = !sHasReadSettings || (sRefreshTicks % 5) == 0;
        sHasReadSettings = YES;

        id enabledValue = VCamCopySetting(VCamEnabledKey);
        if (enabledValue) sEnabled = [enabledValue boolValue];
        VCamSetRuntimeStatus(@"replacementEnabled", @(sEnabled));

        sOffsetX = MAX(-1.0, MIN(1.0, VCamNumber(VCamCopySetting(VCamOffsetXKey), 0.0)));
        sOffsetY = MAX(-1.0, MIN(1.0, VCamNumber(VCamCopySetting(VCamOffsetYKey), 0.0)));
        sZoom = MAX(0.1, MIN(10.0, VCamNumber(VCamCopySetting(VCamZoomKey), 1.0)));
        sRotation = (NSInteger)VCamNumber(VCamCopySetting(VCamRotationKey), 0);
        sMirrored = [VCamCopySetting(VCamMirroredKey) boolValue];
        NSString *fillMode = VCamCopySetting(VCamFillModeKey);
        sFillMode = ![fillMode isKindOfClass:NSString.class] || ![fillMode isEqualToString:@"fit"];
        NSString *cameraTarget = VCamCopySetting(VCamCameraTargetKey);
        sCameraTarget = ([cameraTarget isKindOfClass:NSString.class] && cameraTarget.length)
            ? [cameraTarget copy]
            : @"both";
        sBrightness = MAX(-0.5, MIN(0.5, VCamNumber(VCamCopySetting(VCamBrightnessKey), 0.0)));
        sContrast = MAX(0.5, MIN(2.0, VCamNumber(VCamCopySetting(VCamContrastKey), 1.0)));
        sSaturation = MAX(0.0, MIN(2.0, VCamNumber(VCamCopySetting(VCamSaturationKey), 1.0)));
        sChromaEnabled = [VCamCopySetting(VCamChromaEnabledKey) boolValue];
        NSString *chromaColor = VCamCopySetting(VCamChromaColorKey);
        sChromaColor = ([chromaColor isKindOfClass:NSString.class] && [chromaColor isEqualToString:@"blue"]) ? @"blue" : @"green";
        sChromaSimilarity = MAX(0.05, MIN(0.60, VCamNumber(VCamCopySetting(VCamChromaSimilarityKey), 0.28)));
        sChromaSmoothness = MAX(0.01, MIN(0.40, VCamNumber(VCamCopySetting(VCamChromaSmoothnessKey), 0.08)));

        if (!heavyRefresh) return;

        // Reuse the Enabled value already read above — do not redeclare enabledValue
        // (that caused a compile error / blocked the 0.3.2 RootHide build).
        if (enabledValue) {
            VCamSetRuntimeStatus(@"enabledSettingRead", @"confirmed");
        } else {
            // notify_get_state / plist can briefly miss while SpringBoard is publishing.
            // A transient miss must not restore the live camera feed.
            VCamSetRuntimeStatus(@"enabledSettingRead", @"transient-miss-kept-last-value");
        }
        VCamSetRuntimeStatus(@"replacementEnabled", @(sEnabled));
        VCamSetRuntimeStatus(@"cameraTarget", sCameraTarget ?: @"both");
        VCamSetRuntimeStatus(@"fillMode", sFillMode ? @"fill" : @"fit");
        BOOL videoPaused = [VCamCopySetting(VCamVideoPausedKey) boolValue];

        id pathValue = VCamCopySetting(VCamMediaPathKey);
        NSString *observedPath = [pathValue isKindOfClass:[NSString class]] ? [(NSString *)pathValue copy] : nil;
        NSString *observedType = VCamCopySetting(VCamMediaTypeKey);
        VCamSetRuntimeStatus(@"mediaSelectionReceived", @(observedPath.length > 0));
        VCamSetRuntimeStatus(@"mediaSelectionTransport", @"Shared Plist");
        VCamSetRuntimeStatus(@"mediaSelectionFilename", observedPath.lastPathComponent ?: @"");
        VCamSetRuntimeStatus(@"mediaSelectionType", observedType ?: @"unknown");

        if (!sEnabled) {
            if (sCurrentMode == VCamModeVideo) {
                VCamStopVideoFramePumpLocked();
                VCamSetRuntimeStatus(@"videoFramePump", @"paused-replacement-disabled");
            }
            VCamSetRuntimeStatus(@"replacementRendered", @NO);
            VCamSetRuntimeStatus(@"mediaState", @"disabled");
            VCamSetRuntimeStatus(@"mediaDetail", @"Replacement is turned off");
            return;
        }
        if (![pathValue isKindOfClass:[NSString class]] || [(NSString *)pathValue length] == 0) {
            VCamSetRuntimeStatus(@"replacementRendered", @NO);
            VCamSetRuntimeStatus(@"mediaState", @"no-selection");
            VCamSetRuntimeStatus(@"mediaDetail", @"mediaserverd has not received a selected media path from SpringBoard");
            return;
        }
        newPath = observedPath;
        if ([newPath isEqualToString:sLoadedPath]) {
            if (sCurrentMode == VCamModeVideo && sVideoAsset) {
                if (videoPaused) {
                    if (!sVideoPlaybackPausedByUser) {
                        sVideoPlaybackPausedByUser = YES;
                        VCamStopVideoFramePumpLocked();
                        VCamSetRuntimeStatus(@"videoFramePump", @"paused-by-user");
                    }
                } else if (sVideoPlaybackPausedByUser || sVideoPausedForCameraIdle || !sVideoFrameTimer) {
                    sVideoPlaybackPausedByUser = NO;
                    sVideoPausedForCameraIdle = NO;
                    VCamStartVideoFramePumpLocked();
                }
            }
            return;
        }
        if (sIsLoading && [newPath isEqualToString:sRequestedPath]) return;
        if (sNextLoadRetryTime > CACurrentMediaTime() && [newPath isEqualToString:sRequestedPath]) return;

        sLoadGeneration++;
        generation = sLoadGeneration;
        if (sRequestedPath && ![newPath isEqualToString:sRequestedPath]) {
            sLoadFailureCount = 0;
        }
        sRequestedPath = [newPath copy];
        sNextLoadRetryTime = 0.0;
        sIsLoading = YES;
        sCurrentMode = VCamModeNone;
        sReplacementImage = nil;
        VCamStopVideoPlaybackLocked();
        sHasLoggedFirstRender = NO;
        VCamSetRuntimeStatus(@"replacementRendered", @NO);
        VCamSetRuntimeStatus(@"replacementRenderedAt", nil);
        VCamSetRuntimeStatus(@"renderError", nil);
        VCamSetRuntimeStatus(@"mediaState", @"loading");
        VCamSetRuntimeStatus(@"mediaDetail", @"Opening selected media in the camera service");
        shouldStartLoad = YES;
    }

    if (!shouldStartLoad) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            UIImage *image = nil;
            AVURLAsset *asset = nil;
            CGAffineTransform preferredTransform = CGAffineTransformIdentity;
            BOOL success = VCamDecodeMedia(newPath, &image, &asset, &preferredTransform);

            @synchronized (sLock) {
                if (generation != sLoadGeneration) {
                    return;
                }
                sIsLoading = NO;
                if (!success) {
                    sLoadedPath = nil;
                    sRequestedPath = [newPath copy];
                    sLoadFailureCount++;
                    CFTimeInterval retryDelay = MIN(30.0, 3.0 * (double)sLoadFailureCount);
                    sNextLoadRetryTime = CACurrentMediaTime() + retryDelay;
                    VCamSetRuntimeStatus(@"mediaRetryCount", @(sLoadFailureCount));
                    VCamSetRuntimeStatus(@"mediaRetryAfterSeconds", @(retryDelay));
                    VCamSetRuntimeStatus(@"mediaState", @"load-failed");
                    VCamSetRuntimeStatus(@"replacementRendered", @NO);
                    sCurrentMode = VCamModeNone;
                    sReplacementImage = nil;
                    VCamStopVideoPlaybackLocked();
                    return;
                }
                sLoadedPath = [newPath copy];
                sRequestedPath = nil;
                sLoadFailureCount = 0;
                sNextLoadRetryTime = 0.0;
                VCamSetRuntimeStatus(@"mediaRetryCount", @0);
                if (image) {
                    sReplacementImage = image;
                    sCurrentMode = VCamModeImage;
                    VCamStopVideoPlaybackLocked();
                    VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"Photo ready (%zux%zu)", CGImageGetWidth(image.CGImage), CGImageGetHeight(image.CGImage)]);
                } else {
                    VCamStopVideoPlaybackLocked();
                    sVideoAsset = asset;
                    sVideoPath = [newPath copy];
                    sVideoPreferredTransform = preferredTransform;
                    sCurrentMode = VCamModeVideo;
                    sReplacementImage = nil;
                    sVideoPlaybackPausedByUser = [VCamCopySetting(VCamVideoPausedKey) boolValue];
                    sVideoPausedForCameraIdle = NO;
                    if (!sEnabled || sVideoPlaybackPausedByUser) {
                        if (sVideoPlaybackPausedByUser) VCamSetRuntimeStatus(@"videoFramePump", @"paused-by-user");
                    } else {
                        VCamStartVideoFramePumpLocked();
                    }
                }
            }
        }
    });
}

static CIColorKernel *VCamChromaKernel(void) {
    static CIColorKernel *kernel = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *source =
            @"kernel vec4 vcamChroma(__sample s, vec3 keyColor, float similarity, float smoothness) {"
             " float d = distance(s.rgb, keyColor);"
             " float alpha = smoothstep(similarity, similarity + max(smoothness, 0.001), d);"
             " return vec4(s.rgb, s.a * alpha);"
             "}";
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        kernel = [CIColorKernel kernelWithString:source];
#pragma clang diagnostic pop
    });
    return kernel;
}

static CIImage *VCamApplyLightAdjustments(CIImage *image, CGFloat brightness, CGFloat contrast, CGFloat saturation) {
    if (!image) return image;
    if (fabs(brightness) < 0.0001 && fabs(contrast - 1.0) < 0.0001 && fabs(saturation - 1.0) < 0.0001) return image;
    CIFilter *controls = [CIFilter filterWithName:@"CIColorControls"];
    [controls setValue:image forKey:kCIInputImageKey];
    [controls setValue:@(brightness) forKey:kCIInputBrightnessKey];
    [controls setValue:@(contrast) forKey:kCIInputContrastKey];
    [controls setValue:@(saturation) forKey:kCIInputSaturationKey];
    return controls.outputImage ?: image;
}

static CIImage *VCamApplyChromaKey(CIImage *image, NSString *colorName, CGFloat similarity, CGFloat smoothness) {
    if (!image) return image;
    CIColorKernel *kernel = VCamChromaKernel();
    if (!kernel) return image;
    CIVector *key = [colorName isEqualToString:@"blue"]
        ? [CIVector vectorWithX:0.10 Y:0.20 Z:0.85]
        : [CIVector vectorWithX:0.10 Y:0.78 Z:0.18];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CIImage *keyed = [kernel applyWithExtent:image.extent
                                   arguments:@[image, key, @(similarity), @(smoothness)]];
#pragma clang diagnostic pop
    return keyed ?: image;
}

void drawReplacementOntoBuffer(CVPixelBufferRef targetBuffer) {
    if (!targetBuffer) return;
    VCamEnsureState();

    UIImage *replacementImage = nil;
    CGAffineTransform videoTransform = CGAffineTransformIdentity;
    VCamMode mode = VCamModeNone;
    CGFloat offsetXValue = 0.0;
    CGFloat offsetYValue = 0.0;
    CGFloat zoomValue = 1.0;
    NSInteger rotationValue = 0;
    BOOL mirroredValue = NO;
    BOOL fillModeValue = YES;
    CGFloat brightnessValue = 0.0;
    CGFloat contrastValue = 1.0;
    CGFloat saturationValue = 1.0;
    BOOL chromaEnabledValue = NO;
    NSString *chromaColorValue = @"green";
    CGFloat chromaSimilarityValue = 0.28;
    CGFloat chromaSmoothnessValue = 0.08;
    CIContext *renderContext = nil;
    CGColorSpaceRef renderColorSpace = NULL;

    @synchronized (sLock) {
        if (!sEnabled || sCurrentMode == VCamModeNone || !sRenderContext) return;
        mode = sCurrentMode;
        replacementImage = sReplacementImage;
        videoTransform = sVideoPreferredTransform;
        offsetXValue = sOffsetX;
        offsetYValue = sOffsetY;
        zoomValue = sZoom;
        rotationValue = sRotation;
        mirroredValue = sMirrored;
        fillModeValue = sFillMode;
        brightnessValue = sBrightness;
        contrastValue = sContrast;
        saturationValue = sSaturation;
        chromaEnabledValue = sChromaEnabled;
        chromaColorValue = sChromaColor ?: @"green";
        chromaSimilarityValue = sChromaSimilarity;
        chromaSmoothnessValue = sChromaSmoothness;
        renderContext = sRenderContext;
        renderColorSpace = sRenderColorSpace;
    }

    CIImage *source = nil;
    CVPixelBufferRef videoBuffer = NULL;
    if (mode == VCamModeImage && replacementImage.CGImage) {
        source = [CIImage imageWithCGImage:replacementImage.CGImage];
    } else if (mode == VCamModeVideo) {
        @synchronized (sLock) {
            if (sCurrentVideoBuffer) {
                videoBuffer = sCurrentVideoBuffer;
                CVPixelBufferRetain(videoBuffer);
            }
        }
        if (videoBuffer) {
            source = [CIImage imageWithCVPixelBuffer:videoBuffer];
            if (!CGAffineTransformIsIdentity(videoTransform)) {
                source = [source imageByApplyingTransform:videoTransform];
            }
            CGRect videoExtent = source.extent;
            source = [source imageByApplyingTransform:CGAffineTransformMakeTranslation(-videoExtent.origin.x, -videoExtent.origin.y)];
        }
    }

    if (!source) {
        if (videoBuffer) CVPixelBufferRelease(videoBuffer);
        return;
    }

    size_t targetWidth = CVPixelBufferGetWidth(targetBuffer);
    size_t targetHeight = CVPixelBufferGetHeight(targetBuffer);
    if (targetWidth == 0 || targetHeight == 0) {
        if (videoBuffer) CVPixelBufferRelease(videoBuffer);
        return;
    }
    CGRect targetRect = CGRectMake(0, 0, targetWidth, targetHeight);

    CGRect sourceExtent = source.extent;
    source = [source imageByApplyingTransform:CGAffineTransformMakeTranslation(-sourceExtent.origin.x,
                                                                                -sourceExtent.origin.y)];
    if (mirroredValue) {
        CGFloat sourceWidth = source.extent.size.width;
        source = [source imageByApplyingTransform:CGAffineTransformMake(-1, 0, 0, 1, sourceWidth, 0)];
    }
    CGFloat radians = ((CGFloat)(rotationValue % 360)) * (CGFloat)M_PI / 180.0;
    if (fabs(radians) > 0.0001) source = [source imageByApplyingTransform:CGAffineTransformMakeRotation(radians)];

    CGRect rotatedExtent = source.extent;
    CGFloat widthScale = (CGFloat)targetWidth / MAX(rotatedExtent.size.width, 1.0);
    CGFloat heightScale = (CGFloat)targetHeight / MAX(rotatedExtent.size.height, 1.0);
    CGFloat fitScale = fillModeValue ? MAX(widthScale, heightScale) : MIN(widthScale, heightScale);
    CGFloat scale = fitScale * zoomValue;
    source = [source imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    CGRect scaledExtent = source.extent;

    CGFloat translateX = ((CGFloat)targetWidth - scaledExtent.size.width) / 2.0 - scaledExtent.origin.x;
    CGFloat translateY = ((CGFloat)targetHeight - scaledExtent.size.height) / 2.0 - scaledExtent.origin.y;
    translateX += offsetXValue * (CGFloat)targetWidth;
    translateY -= offsetYValue * (CGFloat)targetHeight;
    source = [source imageByApplyingTransform:CGAffineTransformMakeTranslation(translateX, translateY)];
    source = VCamApplyLightAdjustments(source, brightnessValue, contrastValue, saturationValue);

    CIImage *background = nil;
    if (chromaEnabledValue) {
        source = VCamApplyChromaKey(source, chromaColorValue, chromaSimilarityValue, chromaSmoothnessValue);
        background = [CIImage imageWithCVPixelBuffer:targetBuffer];
    } else {
        background = [[CIImage imageWithColor:[CIColor colorWithRed:0 green:0 blue:0 alpha:1]]
                      imageByCroppingToRect:targetRect];
    }
    CIImage *finalImage = [[source imageByCompositingOverImage:background] imageByCroppingToRect:targetRect];
    // Prefer unlocked CI render; if the surface rejects it, lock for CPU write and retry.
    @try {
        [renderContext render:finalImage toCVPixelBuffer:targetBuffer bounds:targetRect colorSpace:renderColorSpace];
    } @catch (__unused NSException *exception) {
        CVReturn lockStatus = CVPixelBufferLockBaseAddress(targetBuffer, 0);
        if (lockStatus == kCVReturnSuccess) {
            [renderContext render:finalImage toCVPixelBuffer:targetBuffer bounds:targetRect colorSpace:renderColorSpace];
            CVPixelBufferUnlockBaseAddress(targetBuffer, 0);
        } else {
            VCamSetRuntimeStatus(@"renderError", [NSString stringWithFormat:@"CVPixelBuffer lock failed (%d)", (int)lockStatus]);
            if (videoBuffer) CVPixelBufferRelease(videoBuffer);
            return;
        }
    }

    if (videoBuffer) CVPixelBufferRelease(videoBuffer);

    if (!sHasLoggedFirstRender) {
        @synchronized (sLock) {
            if (!sHasLoggedFirstRender) {
                sHasLoggedFirstRender = YES;
                VCamSetRuntimeStatus(@"replacementRendered", @YES);
                VCamSetRuntimeStatus(@"replacementRenderedAt", [NSDate date]);
                VCamSetRuntimeStatus(@"renderedFrameSize", [NSString stringWithFormat:@"%zux%zu", targetWidth, targetHeight]);
            }
        }
    }
}
