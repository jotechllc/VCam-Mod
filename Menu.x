#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#import "vcam_shared.h"
#import "vcam_menu.h"

// iOS 17 / RootHide: SBVolumeHardwareButtonActions selectors vary by build.
// Also hook SpringBoard physical presses and SBVolumeControl so the menu still
// opens when the older volume-action class is missing or not called.

@interface SBVolumeHardwareButtonActions : NSObject
- (void)volumeIncreasePressDownWithModifiers:(long long)modifiers;
- (void)volumeDecreasePressDownWithModifiers:(long long)modifiers;
- (void)volumeIncreasePressDown;
- (void)volumeDecreasePressDown;
@end

@interface SBVolumeControl : NSObject
- (void)handleVolumeButtonWithType:(long long)type down:(BOOL)down;
- (void)increaseVolume;
- (void)decreaseVolume;
@end

@interface SpringBoard : UIApplication
- (BOOL)_handlePhysicalButtonEvent:(UIPressesEvent *)event;
@end

static NSInteger sPendingVolumeDirection = 0;
static CFTimeInterval sPendingVolumeTime = 0;
static CFTimeInterval sLastMenuToggleTime = 0;
static const CFTimeInterval VCamChordWindow = 0.38;
static const CFTimeInterval VCamToggleDebounce = 0.85;
static NSUInteger sVolumeHookAttempts = 0;
static BOOL sVolumeActionHooksInstalled = NO;
static BOOL sVolumeControlHooksInstalled = NO;
static BOOL sPhysicalButtonHooksInstalled = NO;

static void VCamToggleMenuFromHardware(void) {
    CFTimeInterval now = CACurrentMediaTime();
    @synchronized ([VCamMenuPresenter class]) {
        if (sLastMenuToggleTime > 0.0 && now - sLastMenuToggleTime < VCamToggleDebounce) {
            return;
        }
        sLastMenuToggleTime = now;
        sPendingVolumeDirection = 0;
        sPendingVolumeTime = 0;
    }
    NSLog(@"[VCam] hardware chord detected; toggling menu");
    dispatch_async(dispatch_get_main_queue(), ^{
        [VCamMenuPresenter toggleMenu];
    });
}

static void VCamRegisterVolumeDirection(NSInteger direction) {
    if (direction != 1 && direction != -1) return;

    CFTimeInterval now = CACurrentMediaTime();
    BOOL shouldToggle = NO;

    @synchronized ([VCamMenuPresenter class]) {
        if (sLastMenuToggleTime > 0.0 && now - sLastMenuToggleTime < VCamToggleDebounce) {
            return;
        }

        if (sPendingVolumeDirection != 0 && now - sPendingVolumeTime > VCamChordWindow) {
            sPendingVolumeDirection = 0;
            sPendingVolumeTime = 0;
        }

        if (sPendingVolumeDirection == 0) {
            sPendingVolumeDirection = direction;
            sPendingVolumeTime = now;
        } else if (direction == sPendingVolumeDirection) {
            sPendingVolumeDirection = direction;
            sPendingVolumeTime = now;
        } else {
            shouldToggle = YES;
            sPendingVolumeDirection = 0;
            sPendingVolumeTime = 0;
            sLastMenuToggleTime = now;
        }
    }

    if (shouldToggle) {
        NSLog(@"[VCam] Volume Up + Volume Down detected; opening menu");
        dispatch_async(dispatch_get_main_queue(), ^{
            [VCamMenuPresenter toggleMenu];
        });
    }
}

%group VCamVolumeActionHooks
%hook SBVolumeHardwareButtonActions

- (void)volumeIncreasePressDownWithModifiers:(long long)modifiers {
    VCamRegisterVolumeDirection(1);
    %orig(modifiers);
}

- (void)volumeDecreasePressDownWithModifiers:(long long)modifiers {
    VCamRegisterVolumeDirection(-1);
    %orig(modifiers);
}

- (void)volumeIncreasePressDown {
    VCamRegisterVolumeDirection(1);
    %orig;
}

- (void)volumeDecreasePressDown {
    VCamRegisterVolumeDirection(-1);
    %orig;
}

%end
%end

%group VCamVolumeControlHooks
%hook SBVolumeControl

- (void)handleVolumeButtonWithType:(long long)type down:(BOOL)down {
    if (down) {
        // 102 = volume up, 103 = volume down on modern SpringBoard builds.
        if (type == 102) VCamRegisterVolumeDirection(1);
        else if (type == 103) VCamRegisterVolumeDirection(-1);
    }
    %orig(type, down);
}

- (void)increaseVolume {
    VCamRegisterVolumeDirection(1);
    %orig;
}

- (void)decreaseVolume {
    VCamRegisterVolumeDirection(-1);
    %orig;
}

%end
%end

%group VCamPhysicalButtonHooks
%hook SpringBoard

- (BOOL)_handlePhysicalButtonEvent:(UIPressesEvent *)event {
    BOOL upPressed = NO;
    BOOL downPressed = NO;
    for (UIPress *press in event.allPresses.allObjects) {
        // force == 1 means the press is active/down in SpringBoard press events.
        if (press.type == (UIPressType)102 && press.force == 1) upPressed = YES;
        if (press.type == (UIPressType)103 && press.force == 1) downPressed = YES;
    }
    if (upPressed && downPressed) {
        VCamToggleMenuFromHardware();
    }
    return %orig(event);
}

%end
%end

static BOOL VCamClassHasSelector(const char *className, const char *selectorName) {
    Class cls = objc_getClass(className);
    if (!cls) return NO;
    return class_getInstanceMethod(cls, sel_registerName(selectorName)) != NULL;
}

static void VCamTryInstallVolumeHooks(void) {
    sVolumeHookAttempts++;

    if (!sVolumeActionHooksInstalled) {
        Class actionsClass = objc_getClass("SBVolumeHardwareButtonActions");
        BOOL hasModern = VCamClassHasSelector("SBVolumeHardwareButtonActions", "volumeIncreasePressDownWithModifiers:")
            && VCamClassHasSelector("SBVolumeHardwareButtonActions", "volumeDecreasePressDownWithModifiers:");
        BOOL hasLegacy = VCamClassHasSelector("SBVolumeHardwareButtonActions", "volumeIncreasePressDown")
            && VCamClassHasSelector("SBVolumeHardwareButtonActions", "volumeDecreasePressDown");
        if (actionsClass && (hasModern || hasLegacy)) {
            %init(VCamVolumeActionHooks);
            sVolumeActionHooksInstalled = YES;
            NSLog(@"[VCam] Installed SBVolumeHardwareButtonActions hooks");
        }
    }

    if (!sVolumeControlHooksInstalled) {
        Class volumeClass = objc_getClass("SBVolumeControl");
        BOOL hasTyped = VCamClassHasSelector("SBVolumeControl", "handleVolumeButtonWithType:down:");
        BOOL hasIncDec = VCamClassHasSelector("SBVolumeControl", "increaseVolume")
            && VCamClassHasSelector("SBVolumeControl", "decreaseVolume");
        if (volumeClass && (hasTyped || hasIncDec)) {
            %init(VCamVolumeControlHooks);
            sVolumeControlHooksInstalled = YES;
            NSLog(@"[VCam] Installed SBVolumeControl hooks");
        }
    }

    if (!sPhysicalButtonHooksInstalled) {
        if (VCamClassHasSelector("SpringBoard", "_handlePhysicalButtonEvent:")) {
            %init(VCamPhysicalButtonHooks);
            sPhysicalButtonHooksInstalled = YES;
            NSLog(@"[VCam] Installed SpringBoard physical button hooks");
        }
    }

    BOOL anyInstalled = sVolumeActionHooksInstalled || sVolumeControlHooksInstalled || sPhysicalButtonHooksInstalled;
    if (anyInstalled) {
        NSLog(@"[VCam] Volume activation ready (action=%d control=%d physical=%d)",
              sVolumeActionHooksInstalled, sVolumeControlHooksInstalled, sPhysicalButtonHooksInstalled);
        return;
    }

    if (sVolumeHookAttempts < 120) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(NSEC_PER_SEC / 2)),
                       dispatch_get_main_queue(), ^{
            VCamTryInstallVolumeHooks();
        });
    } else {
        NSLog(@"[VCam] Volume hooks unavailable; use the floating VCam button");
    }
}

%ctor {
    @autoreleasepool {
        NSLog(@"[VCam] SpringBoard menu tweak loaded in %@", NSProcessInfo.processInfo.processName);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(NSEC_PER_SEC / 2)),
                       dispatch_get_main_queue(), ^{
            VCamTryInstallVolumeHooks();
            [VCamMenuPresenter installOverlay];
        });
    }
}
