#import "image_utils.h"
#import "vcam_shared.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <dispatch/dispatch.h>
#import <QuartzCore/QuartzCore.h>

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
    // Avoid Darwin/plist reads on every frame — target changes rarely.
    static NSString *sCachedTarget = nil;
    static CFTimeInterval sCachedAt = 0;
    CFTimeInterval now = CACurrentMediaTime();
    if (!sCachedTarget || (now - sCachedAt) > 0.5) {
        NSString *target = VCamCopySetting(VCamCameraTargetKey);
        sCachedTarget = ([target isKindOfClass:NSString.class] && target.length) ? [target copy] : @"both";
        sCachedAt = now;
    }
    if ([sCachedTarget isEqualToString:@"both"]) return YES;
    NSString *position = VCamCameraPositionForOutput(output);
    static CFTimeInterval sLastPosLog = 0;
    if ((now - sLastPosLog) > 2.0) {
        VCamSetRuntimeStatus(@"lastCameraPosition", position);
        sLastPosLog = now;
    }
    if ([position isEqualToString:@"unknown"]) return YES;
    return [position isEqualToString:sCachedTarget];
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
    // Prefer pixel-buffer presence over mediaType fourcc. Some iOS 17 preview
    // paths report unexpected mediaType values; audio/metadata buffers have no
    // image buffer and are skipped inside VCamReplaceVideoSampleBuffer.
    if (sampleBuffer && CMSampleBufferGetImageBuffer(sampleBuffer)) {
        VCamReplaceVideoSampleBuffer(sampleBuffer, self, @"BWNodeOutput.emitSampleBuffer");
    }
    %orig(sampleBuffer);
}

%end
%end

// Subclasses that override emitSampleBuffer: bypass the BWNodeOutput Logos hook.
// Swizzle those class-local IMPs so live preview still gets replaced on iOS 17.
static NSUInteger sVCamSubclassHooks = 0;

static void VCamSwizzleEmitSampleBuffer(Class cls) {
    if (!cls) return;
    SEL selector = sel_registerName("emitSampleBuffer:");
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return;

    Class superCls = class_getSuperclass(cls);
    Method superMethod = superCls ? class_getInstanceMethod(superCls, selector) : NULL;
    IMP existing = method_getImplementation(method);
    if (superMethod && method_getImplementation(superMethod) == existing) {
        // Inherited from an ancestor we already hook — nothing to do.
        return;
    }

    const char *typeEncoding = method_getTypeEncoding(method);
    IMP originalIMP = existing;
    IMP replacementIMP = imp_implementationWithBlock(^void(id self, CMSampleBufferRef sampleBuffer) {
        if (sampleBuffer && CMSampleBufferGetImageBuffer(sampleBuffer)) {
            NSString *label = [NSString stringWithFormat:@"%@.emitSampleBuffer", NSStringFromClass(cls)];
            VCamReplaceVideoSampleBuffer(sampleBuffer, self, label);
        }
        ((void (*)(id, SEL, CMSampleBufferRef))originalIMP)(self, selector, sampleBuffer);
    });
    if (!class_addMethod(cls, selector, replacementIMP, typeEncoding)) {
        method_setImplementation(method, replacementIMP);
    }
    sVCamSubclassHooks++;
}

static void VCamHookBWNodeOutputSubclasses(void) {
    Class root = objc_getClass("BWNodeOutput");
    if (!root) return;

    unsigned int classCount = 0;
    Class *classes = objc_copyClassList(&classCount);
    if (!classes) return;

    for (unsigned int index = 0; index < classCount; index++) {
        Class candidate = classes[index];
        Class cursor = candidate;
        BOOL isSubclass = NO;
        while (cursor) {
            if (cursor == root) {
                isSubclass = (candidate != root);
                break;
            }
            cursor = class_getSuperclass(cursor);
        }
        if (!isSubclass) continue;
        // Only touch classes that declare their own emitSampleBuffer:.
        Method own = class_getInstanceMethod(candidate, sel_registerName("emitSampleBuffer:"));
        Method parent = class_getInstanceMethod(class_getSuperclass(candidate), sel_registerName("emitSampleBuffer:"));
        if (!own) continue;
        if (parent && method_getImplementation(own) == method_getImplementation(parent)) continue;
        VCamSwizzleEmitSampleBuffer(candidate);
    }
    free(classes);
    VCamSetRuntimeStatus(@"subclassHookCount", @(sVCamSubclassHooks));
}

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
        VCamHookBWNodeOutputSubclasses();
        sVCamHookInstalled = YES;
        VCamSetRuntimeStatus(@"hookState", @"installed");
        VCamSetRuntimeStatus(@"hookInstalledAt", [NSDate date]);
        VCamSetRuntimeStatus(@"hookAttempts", @(sVCamHookAttempts));
        VCamSetRuntimeStatus(@"subclassHookCount", @(sVCamSubclassHooks));
        NSLog(@"[VCam] installed BWNodeOutput emitSampleBuffer: hook (+%lu subclasses) from CMCapture",
              (unsigned long)sVCamSubclassHooks);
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
