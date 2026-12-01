#import "image_utils.h"
#import "vcam_shared.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <dispatch/dispatch.h>

// BWNodeOutput is declared by Apple's private CMCapture framework. On some
// iOS builds it is not registered when a camera daemon first loads third-party
// tweaks. Load CMCapture explicitly, then install the Logos group only after
// the class and selector are confirmed to exist.
//
// Still-image nodes cover photo capture paths that never call emitSampleBuffer:
// on the live preview output. Install those hooks opportunistically when present.

static NSString *VCamCameraPositionForOutput(id output) {
    if (!output) return @"unknown";
    @try {
        id node = nil;
        if ([output respondsToSelector:sel_registerName("node")]) {
            node = ((id (*)(id, SEL))objc_msgSend)(output, sel_registerName("node"));
        }
        for (NSInteger depth = 0; node && depth < 10; depth++) {
            NSArray<NSString *> *keys = @[@"position", @"cameraPosition", @"devicePosition", @"portType", @"captureDevice", @"sourceDevice"];
            for (NSString *key in keys) {
                @try {
                    id value = [node valueForKey:key];
                    if ([value respondsToSelector:@selector(integerValue)] && ![value isKindOfClass:NSString.class]) {
                        // AVCaptureDevicePosition: Back=1, Front=2
                        NSInteger position = [value integerValue];
                        if (position == 2) return @"front";
                        if (position == 1) return @"back";
                    }
                    if ([value isKindOfClass:NSString.class]) {
                        NSString *text = [(NSString *)value lowercaseString];
                        if ([text containsString:@"front"]) return @"front";
                        if ([text containsString:@"back"] || [text containsString:@"rear"]) return @"back";
                    }
                    if (value && [value respondsToSelector:sel_registerName("position")]) {
                        NSInteger position = ((NSInteger (*)(id, SEL))objc_msgSend)(value, sel_registerName("position"));
                        if (position == 2) return @"front";
                        if (position == 1) return @"back";
                    }
                } @catch (__unused NSException *exception) {
                }
            }

            if ([node respondsToSelector:sel_registerName("inputNode")]) {
                node = ((id (*)(id, SEL))objc_msgSend)(node, sel_registerName("inputNode"));
            } else if ([node respondsToSelector:sel_registerName("sourceNode")]) {
                node = ((id (*)(id, SEL))objc_msgSend)(node, sel_registerName("sourceNode"));
            } else {
                break;
            }
        }
    } @catch (__unused NSException *exception) {
    }
    return @"unknown";
}

static BOOL VCamShouldReplaceCamera(id output) {
    NSString *target = VCamCopySetting(VCamCameraTargetKey);
    if (![target isKindOfClass:NSString.class] || target.length == 0 || [target isEqualToString:@"both"]) {
        return YES;
    }
    NSString *position = VCamCameraPositionForOutput(output);
    VCamSetRuntimeStatus(@"lastCameraPosition", position);
    if ([position isEqualToString:@"unknown"]) return YES;
    return [position isEqualToString:target];
}

static void VCamReplaceVideoSampleBuffer(CMSampleBufferRef sampleBuffer, id output, NSString *pathLabel) {
    CVPixelBufferRef imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!imageBuffer) return;
    if (!VCamShouldReplaceCamera(output)) return;

    static dispatch_once_t sFirstVideoBuffer;
    dispatch_once(&sFirstVideoBuffer, ^{
        NSString *dimensions = [NSString stringWithFormat:@"%zux%zu",
                                CVPixelBufferGetWidth(imageBuffer),
                                CVPixelBufferGetHeight(imageBuffer)];
        VCamSetRuntimeStatus(@"cameraFramesSeen", @YES);
        VCamSetRuntimeStatus(@"firstCameraFrameAt", [NSDate date]);
        VCamSetRuntimeStatus(@"cameraFrameSize", dimensions);
        VCamSetRuntimeStatus(@"cameraHookPath", pathLabel ?: @"unknown");
        VCamSetRuntimeStatus(@"lastCameraPosition", VCamCameraPositionForOutput(output));
        NSLog(@"[VCam] first video frame reached %@ (%@)", pathLabel ?: @"hook", dimensions);
    });

    @autoreleasepool {
        loadReplacementMedia();
        // CIContext renders directly to CVPixelBuffer. Locking the base address
        // is only needed for CPU byte access and can force costly synchronization
        // on GPU-backed camera buffers, causing preview stutter.
        @try {
            drawReplacementOntoBuffer(imageBuffer);
        } @catch (NSException *exception) {
            VCamSetRuntimeStatus(@"renderError", exception.reason ?: @"Unknown render exception");
            NSLog(@"[VCam] Failed to render replacement media: %@", exception);
        }
    }
}

%group VCamCaptureHooks

%hook BWNodeOutput

- (void)emitSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    unsigned int mediaType = ((unsigned int (*)(id, SEL))objc_msgSend)(self, sel_registerName("mediaType"));
    if (mediaType != 'vide') {
        %orig(sampleBuffer);
        return;
    }

    VCamReplaceVideoSampleBuffer(sampleBuffer, self, @"BWNodeOutput.emitSampleBuffer");
    %orig(sampleBuffer);
}

%end
%end

%group VCamStillScalerHooks

%hook BWStillImageScalerNode

- (void)renderSampleBuffer:(CMSampleBufferRef)sampleBuffer forInput:(id)input {
    if (sampleBuffer) {
        VCamReplaceVideoSampleBuffer(sampleBuffer, self, @"BWStillImageScalerNode.renderSampleBuffer");
    }
    %orig(sampleBuffer, input);
}

%end
%end

%group VCamPhotoEncoderHooks

%hook BWPhotoEncoderNode

- (void)renderSampleBuffer:(CMSampleBufferRef)sampleBuffer forInput:(id)input {
    if (sampleBuffer) {
        VCamReplaceVideoSampleBuffer(sampleBuffer, self, @"BWPhotoEncoderNode.renderSampleBuffer");
    }
    %orig(sampleBuffer, input);
}

%end
%end

static void *sCMCaptureHandle = NULL;
static BOOL sVCamHookInstalled = NO;
static BOOL sVCamStillScalerInstalled = NO;
static BOOL sVCamPhotoEncoderInstalled = NO;
static NSUInteger sVCamHookAttempts = 0;

static BOOL VCamLoadCMCapture(void) {
    if (sCMCaptureHandle) return YES;

    static const char *const kCMCapturePaths[] = {
        "/System/Library/PrivateFrameworks/CMCapture.framework/CMCapture",
        "/System/Library/PrivateFrameworks/CMCapture.framework/CMCapture.framework",
        "/System/Library/PrivateFrameworks/CMCapture.framework",
        NULL
    };

    for (const char *const *path = kCMCapturePaths; *path; path++) {
        sCMCaptureHandle = dlopen(*path, RTLD_NOW | RTLD_GLOBAL);
        if (sCMCaptureHandle) {
            VCamSetRuntimeStatus(@"cmCapturePath", [NSString stringWithUTF8String:*path]);
            return YES;
        }
    }

    const char *error = dlerror();
    VCamSetRuntimeStatus(@"hookDetail", error ? [NSString stringWithUTF8String:error] : @"CMCapture dlopen failed");
    return NO;
}

static Method VCamInstanceMethod(const char *className, const char *selectorName) {
    Class cls = objc_getClass(className);
    if (!cls) return NULL;
    return class_getInstanceMethod(cls, sel_registerName(selectorName));
}

static void VCamTryInstallStillImageHooks(void) {
    Method scaler = VCamInstanceMethod("BWStillImageScalerNode", "renderSampleBuffer:forInput:");
    Method encoder = VCamInstanceMethod("BWPhotoEncoderNode", "renderSampleBuffer:forInput:");

    if (scaler && !sVCamStillScalerInstalled) {
        %init(VCamStillScalerHooks);
        sVCamStillScalerInstalled = YES;
        NSLog(@"[VCam] installed BWStillImageScalerNode hook");
    }
    if (encoder && !sVCamPhotoEncoderInstalled) {
        %init(VCamPhotoEncoderHooks);
        sVCamPhotoEncoderInstalled = YES;
        NSLog(@"[VCam] installed BWPhotoEncoderNode hook");
    }

    if (sVCamStillScalerInstalled || sVCamPhotoEncoderInstalled) {
        VCamSetRuntimeStatus(@"stillHookState", @"installed");
    } else {
        VCamSetRuntimeStatus(@"stillHookState", @"unavailable");
    }
    VCamSetRuntimeStatus(@"stillHookScaler", @(sVCamStillScalerInstalled));
    VCamSetRuntimeStatus(@"stillHookEncoder", @(sVCamPhotoEncoderInstalled));
}

static void VCamTryInstallCaptureHook(void) {
    if (sVCamHookInstalled) return;
    sVCamHookAttempts++;

    (void)VCamLoadCMCapture();

    Class outputClass = objc_getClass("BWNodeOutput");
    SEL outputSelector = sel_registerName("emitSampleBuffer:");
    Method outputMethod = outputClass ? class_getInstanceMethod(outputClass, outputSelector) : NULL;

    if (outputClass && outputMethod) {
        %init(VCamCaptureHooks);
        sVCamHookInstalled = YES;
        VCamSetRuntimeStatus(@"hookState", @"installed");
        VCamSetRuntimeStatus(@"hookInstalledAt", [NSDate date]);
        VCamSetRuntimeStatus(@"hookAttempts", @(sVCamHookAttempts));
        NSLog(@"[VCam] installed BWNodeOutput emitSampleBuffer: hook from CMCapture");
        VCamTryInstallStillImageHooks();
        return;
    }

    NSString *state = outputClass ? @"selector-not-found" : @"class-not-found";
    VCamSetRuntimeStatus(@"hookState", state);
    VCamSetRuntimeStatus(@"hookAttempts", @(sVCamHookAttempts));
    if (!outputClass) {
        const char *error = dlerror();
        VCamSetRuntimeStatus(@"hookDetail", error ? [NSString stringWithUTF8String:error] : @"BWNodeOutput is not registered yet");
    } else {
        VCamSetRuntimeStatus(@"hookDetail", @"BWNodeOutput exists but emitSampleBuffer: is missing");
    }

    // Retry while the camera daemon is still bringing up its capture framework stack.
    // iOS 17.x can delay CMCapture class registration after mediaserverd starts.
    if (sVCamHookAttempts < 60) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            VCamTryInstallCaptureHook();
        });
    } else {
        VCamSetRuntimeStatus(@"hookState", @"failed");
        VCamTryInstallStillImageHooks();
    }
}

%ctor {
    @autoreleasepool {
        VCamResetRuntimeStatus();
        NSString *processName = NSProcessInfo.processInfo.processName;
        NSLog(@"[VCam] camera daemon tweak loaded in %@; CMCapture hook installation starting", processName);
        VCamTryInstallCaptureHook();
    }
}
