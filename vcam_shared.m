#import "vcam_shared.h"
#import <sys/stat.h>
#import <notify.h>
#import <time.h>
#import <dispatch/dispatch.h>

#if VCAM_ROOTHIDE
#import <roothide.h>
#endif

NSString * const VCamPreferenceDomain = @"com.tinysweet.vcamios";
NSString * const VCamMediaPathKey = @"MediaPath";
NSString * const VCamMediaTypeKey = @"MediaType";
NSString * const VCamEnabledKey = @"Enabled";
NSString * const VCamOffsetXKey = @"OffsetX";
NSString * const VCamOffsetYKey = @"OffsetY";
NSString * const VCamRotationKey = @"Rotation";
NSString * const VCamZoomKey = @"Zoom";
NSString * const VCamVideoPausedKey = @"VideoPaused";
NSString * const VCamMirroredKey = @"Mirrored";
NSString * const VCamLoopVideoKey = @"LoopVideo";
NSString * const VCamCameraTargetKey = @"CameraTarget";
NSString * const VCamFillModeKey = @"FillMode";
NSString * const VCamBrightnessKey = @"Brightness";
NSString * const VCamContrastKey = @"Contrast";
NSString * const VCamSaturationKey = @"Saturation";
NSString * const VCamChromaEnabledKey = @"ChromaEnabled";
NSString * const VCamChromaColorKey = @"ChromaColor";
NSString * const VCamChromaSimilarityKey = @"ChromaSimilarity";
NSString * const VCamChromaSmoothnessKey = @"ChromaSmoothness";
NSString * const VCamControlOpacityKey = @"ControlOpacity";
NSString * const VCamRuntimeVersion = @"0.3.7";

static NSString * const VCamLiveOffsetsStateName = @"com.tinysweet.vcamios.live.offsets";

// LordVCam / working RootHide virtual cams share state through jailbreak tmp,
// not /var/mobile/Media. mediaserverd and SpringBoard often see different views
// of the Media tree under RootHide, which made the menu show "hook not installed"
// even when the daemon dylib was loaded (Darwin heartbeat still worked).
static NSString *sResolvedSharedDirectory = nil;

static BOOL VCamDirectoryIsWritable(NSString *directory) {
    if (directory.length == 0) return NO;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *error = nil;
    if (![fm createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:@{ NSFilePosixPermissions: @0777 } error:&error]) {
        return NO;
    }
    chmod(directory.fileSystemRepresentation, 0777);
    NSString *probe = [directory stringByAppendingPathComponent:@".vcam-write-test"];
    NSData *payload = [@"ok" dataUsingEncoding:NSUTF8StringEncoding];
    if (![payload writeToFile:probe atomically:YES]) return NO;
    [fm removeItemAtPath:probe error:nil];
    return YES;
}

static NSString *VCamSharedDirectory(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableArray<NSString *> *candidates = [NSMutableArray array];
#if VCAM_ROOTHIDE
        NSString *jb = jbroot(@"/var/tmp/VCamStudio");
        if (jb.length) [candidates addObject:jb];
#endif
        [candidates addObject:@"/private/var/tmp/VCamStudio"];
        [candidates addObject:@"/var/tmp/VCamStudio"];
        // Last-resort path that SpringBoard can usually create even when jb tmp fails.
        [candidates addObject:@"/var/mobile/Media/VCam"];

        for (NSString *candidate in candidates) {
            if (VCamDirectoryIsWritable(candidate)) {
                sResolvedSharedDirectory = [candidate copy];
                break;
            }
        }
        if (!sResolvedSharedDirectory) {
#if VCAM_ROOTHIDE
            sResolvedSharedDirectory = jbroot(@"/var/tmp/VCamStudio") ?: @"/private/var/tmp/VCamStudio";
#else
            sResolvedSharedDirectory = @"/private/var/tmp/VCamStudio";
#endif
        }
        NSLog(@"[VCam] shared IPC directory: %@", sResolvedSharedDirectory);
    });
    return sResolvedSharedDirectory;
}

static NSArray<NSString *> *VCamLegacySharedDirectories(void) {
    // Read fallbacks so upgrades from 0.3.x keep working until media is re-imported.
    return @[
        @"/private/var/tmp/VCamStudio",
        @"/var/tmp/VCamStudio",
        @"/var/mobile/Media/VCam"
    ];
}

static NSString *VCamPreferencesDirectory(void) {
    return VCamSharedDirectory();
}

static NSString *VCamPreferencesFilePath(void) {
    return [VCamPreferencesDirectory() stringByAppendingPathComponent:@"settings.plist"];
}

static NSArray<NSString *> *VCamPreferencesSearchPaths(void) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSString *primary = VCamPreferencesFilePath();
    if (primary) [paths addObject:primary];
    for (NSString *directory in VCamLegacySharedDirectories()) {
        NSString *candidate = [directory stringByAppendingPathComponent:@"settings.plist"];
        if (candidate.length && ![paths containsObject:candidate]) [paths addObject:candidate];
    }
    return paths;
}

// On iOS 17.x (including 17.5.1) the supported camera path for this tweak is
// mediaserverd. cameracaptured / applecamerad exist on some builds.
static NSArray<NSString *> *VCamCameraDaemonNames(void) {
    return @[@"mediaserverd", @"cameracaptured", @"applecamerad"];
}

static NSString *VCamCurrentDaemonName(void) {
    NSString *name = NSProcessInfo.processInfo.processName.lowercaseString;
    for (NSString *candidate in VCamCameraDaemonNames()) {
        if ([name isEqualToString:candidate]) return candidate;
    }
    return name.length ? name : @"unknown";
}

static NSString *VCamRuntimeStatusDirectory(void) {
    return [VCamSharedDirectory() stringByAppendingPathComponent:@"Status"];
}

static NSString *VCamRuntimeStatusFilePathForProcess(NSString *processName) {
    NSString *filename = [NSString stringWithFormat:@"runtime-status-%@.plist", processName];
    return [VCamRuntimeStatusDirectory() stringByAppendingPathComponent:filename];
}

static NSArray<NSString *> *VCamRuntimeStatusSearchPathsForProcess(NSString *processName) {
    NSString *filename = [NSString stringWithFormat:@"runtime-status-%@.plist", processName];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSString *primary = VCamRuntimeStatusFilePathForProcess(processName);
    if (primary) [paths addObject:primary];
    for (NSString *directory in VCamLegacySharedDirectories()) {
        NSString *candidate = [[directory stringByAppendingPathComponent:@"Status"] stringByAppendingPathComponent:filename];
        if (candidate.length && ![paths containsObject:candidate]) [paths addObject:candidate];
    }
    return paths;
}

static BOOL VCamEnsureRuntimeStatusDirectory(void) {
    NSString *directory = VCamRuntimeStatusDirectory();
    NSError *error = nil;
    BOOL ok = [[NSFileManager defaultManager] createDirectoryAtPath:directory
                                         withIntermediateDirectories:YES
                                                          attributes:@{ NSFilePosixPermissions: @0777 }
                                                               error:&error];
    if (ok) chmod(directory.fileSystemRepresentation, 0777);
    if (!ok) NSLog(@"[VCam] cannot create runtime status directory %@: %@", directory, error);
    return ok;
}

static NSString *VCamStatusStateName(NSString *processName, NSString *key) {
    return [NSString stringWithFormat:@"%@.status.%@.%@", VCamPreferenceDomain, processName, key];
}

static NSDictionary *VCamReadRuntimeStatusForProcess(NSString *processName) {
    NSMutableDictionary *status = [NSMutableDictionary dictionary];
    for (NSString *path in VCamRuntimeStatusSearchPathsForProcess(processName)) {
        NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:path];
        if (![disk isKindOfClass:NSDictionary.class]) continue;
        [status addEntriesFromDictionary:disk];
        break;
    }
    return status;
}

static NSString *VCamHeartbeatName(NSString *processName) {
    return [NSString stringWithFormat:@"com.tinysweet.vcamios.heartbeat.%@", processName];
}

// Darwin notify state is shared by SpringBoard and mediaserverd even when
// RootHide gives the processes different filesystem views. Tokens themselves
// are process-local, so each process registers its own token for the same name.
static int VCamNotifyTokenForName(NSString *name) {
    static NSMutableDictionary<NSString *, NSNumber *> *tokens;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        tokens = [NSMutableDictionary dictionary];
    });

    @synchronized (tokens) {
        NSNumber *cached = tokens[name];
        if (cached) return cached.intValue;

        int token = NOTIFY_TOKEN_INVALID;
        uint32_t status = notify_register_check(name.UTF8String, &token);
        if (status != NOTIFY_STATUS_OK || token == NOTIFY_TOKEN_INVALID) {
            NSLog(@"[VCam] notify_register_check failed for %@: %u", name, status);
            return NOTIFY_TOKEN_INVALID;
        }
        tokens[name] = @(token);
        return token;
    }
}

static int VCamNotifyToken(NSString *processName) {
    return VCamNotifyTokenForName(VCamHeartbeatName(processName));
}

static NSString *VCamSettingStateName(NSString *key) {
    return [NSString stringWithFormat:@"%@.setting.%@", VCamPreferenceDomain, key];
}

static NSString *VCamSettingChunkStateName(NSString *key, NSUInteger chunkIndex) {
    return [NSString stringWithFormat:@"%@.chunk.%lu", VCamSettingStateName(key), (unsigned long)chunkIndex];
}

// Darwin notify state is a uint64 value. Store UTF-8 setting values as ordered
// 8-byte chunks, then publish the byte length last as the commit marker. This
// transports MediaPath across RootHide process filesystem views without relying
// on SpringBoard and mediaserverd seeing the same plist file.
static BOOL VCamReadPublishedStringSetting(NSString *key, NSString **valueOut) {
    int lengthToken = VCamNotifyTokenForName([VCamSettingStateName(key) stringByAppendingString:@".length"]);
    if (lengthToken == NOTIFY_TOKEN_INVALID) return NO;

    uint64_t encodedLength = 0;
    if (notify_get_state(lengthToken, &encodedLength) != NOTIFY_STATUS_OK || encodedLength == 0) return NO;
    // UINT64_MAX is the in-progress publish marker. Treat it as not ready so
    // readers never temporarily observe Enabled=NO / empty MediaPath.
    if (encodedLength == UINT64_MAX) return NO;
    if (encodedLength > 4097) return NO;

    NSUInteger byteLength = (NSUInteger)(encodedLength - 1);
    NSMutableData *data = [NSMutableData dataWithLength:byteLength];
    uint8_t *bytes = (uint8_t *)data.mutableBytes;
    NSUInteger chunkCount = (byteLength + 7) / 8;

    for (NSUInteger chunkIndex = 0; chunkIndex < chunkCount; chunkIndex++) {
        int token = VCamNotifyTokenForName(VCamSettingChunkStateName(key, chunkIndex));
        if (token == NOTIFY_TOKEN_INVALID) return NO;
        uint64_t chunkValue = 0;
        if (notify_get_state(token, &chunkValue) != NOTIFY_STATUS_OK) return NO;
        for (NSUInteger byteIndex = 0; byteIndex < 8; byteIndex++) {
            NSUInteger destinationIndex = chunkIndex * 8 + byteIndex;
            if (destinationIndex >= byteLength) break;
            bytes[destinationIndex] = (uint8_t)((chunkValue >> (byteIndex * 8)) & 0xff);
        }
    }

    NSString *decoded = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!decoded) return NO;
    if (valueOut) *valueOut = decoded;
    return YES;
}

static void VCamPublishStringSetting(NSString *key, NSString *value) {
    NSData *data = [(value ?: @"") dataUsingEncoding:NSUTF8StringEncoding];
    if (!data || data.length > 4096) {
        NSLog(@"[VCam] setting %@ is too large for shared state", key);
        return;
    }

    int lengthToken = VCamNotifyTokenForName([VCamSettingStateName(key) stringByAppendingString:@".length"]);
    if (lengthToken == NOTIFY_TOKEN_INVALID || notify_set_state(lengthToken, UINT64_MAX) != NOTIFY_STATUS_OK) {
        NSLog(@"[VCam] failed to begin publishing shared setting %@", key);
        return;
    }

    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger chunkCount = (data.length + 7) / 8;
    for (NSUInteger chunkIndex = 0; chunkIndex < chunkCount; chunkIndex++) {
        uint64_t chunkValue = 0;
        for (NSUInteger byteIndex = 0; byteIndex < 8; byteIndex++) {
            NSUInteger sourceIndex = chunkIndex * 8 + byteIndex;
            if (sourceIndex >= data.length) break;
            chunkValue |= ((uint64_t)bytes[sourceIndex]) << (byteIndex * 8);
        }
        int token = VCamNotifyTokenForName(VCamSettingChunkStateName(key, chunkIndex));
        if (token == NOTIFY_TOKEN_INVALID || notify_set_state(token, chunkValue) != NOTIFY_STATUS_OK) {
            NSLog(@"[VCam] failed to publish shared setting %@ chunk %lu", key, (unsigned long)chunkIndex);
            return;
        }
    }

    // Publish the length only after every chunk is written so readers never
    // interpret a partially updated path as a complete selection.
    if (notify_set_state(lengthToken, (uint64_t)data.length + 1) != NOTIFY_STATUS_OK) {
        NSLog(@"[VCam] failed to commit shared setting %@", key);
        return;
    }
    notify_post(VCamSettingStateName(key).UTF8String);
}

static NSString *VCamSerializeSettingValue(NSString *key, id value) {
    if (!value) return @"";
    if ([value isKindOfClass:NSString.class]) return value;
    if ([key isEqualToString:VCamEnabledKey] || [key isEqualToString:VCamVideoPausedKey] ||
        [key isEqualToString:VCamMirroredKey] || [key isEqualToString:VCamLoopVideoKey] ||
        [key isEqualToString:VCamChromaEnabledKey]) {
        return [value respondsToSelector:@selector(boolValue)] && [value boolValue] ? @"1" : @"0";
    }
    if ([value respondsToSelector:@selector(stringValue)]) return [value stringValue];
    return [value description] ?: @"";
}

static id VCamDeserializeSettingValue(NSString *key, NSString *value) {
    if (value.length == 0) return nil;
    if ([key isEqualToString:VCamEnabledKey] || [key isEqualToString:VCamVideoPausedKey] ||
        [key isEqualToString:VCamMirroredKey] || [key isEqualToString:VCamLoopVideoKey] ||
        [key isEqualToString:VCamChromaEnabledKey]) return @([value boolValue]);
    if ([key isEqualToString:VCamOffsetXKey] || [key isEqualToString:VCamOffsetYKey] || [key isEqualToString:VCamZoomKey] ||
        [key isEqualToString:VCamBrightnessKey] || [key isEqualToString:VCamContrastKey] ||
        [key isEqualToString:VCamSaturationKey] || [key isEqualToString:VCamChromaSimilarityKey] ||
        [key isEqualToString:VCamChromaSmoothnessKey] || [key isEqualToString:VCamControlOpacityKey]) {
        return @([value doubleValue]);
    }
    if ([key isEqualToString:VCamRotationKey]) return @([value integerValue]);
    if ([key isEqualToString:VCamCameraTargetKey] || [key isEqualToString:VCamFillModeKey] ||
        [key isEqualToString:VCamChromaColorKey]) return value;
    return value;
}

static uint64_t VCamReadHeartbeatForProcess(NSString *processName) {
    int token = VCamNotifyToken(processName);
    if (token == NOTIFY_TOKEN_INVALID) return 0;
    uint64_t timestamp = 0;
    if (notify_get_state(token, &timestamp) != NOTIFY_STATUS_OK) return 0;
    return timestamp;
}

static void VCamPublishHeartbeatForProcess(NSString *processName) {
    int token = VCamNotifyToken(processName);
    if (token == NOTIFY_TOKEN_INVALID) return;
    uint64_t timestamp = (uint64_t)time(NULL);
    if (notify_set_state(token, timestamp) == NOTIFY_STATUS_OK) {
        notify_post(VCamHeartbeatName(processName).UTF8String);
    }
}

static BOOL VCamEnsurePreferencesDirectory(void) {
    NSString *directory = VCamPreferencesDirectory();
    NSError *error = nil;
    BOOL ok = [[NSFileManager defaultManager] createDirectoryAtPath:directory
                                         withIntermediateDirectories:YES
                                                          attributes:@{ NSFilePosixPermissions: @0777 }
                                                               error:&error];
    if (ok) chmod(directory.fileSystemRepresentation, 0777);
    if (!ok) NSLog(@"[VCam] cannot create preferences directory %@: %@", directory, error);
    return ok;
}

void VCamPublishLiveOffsets(CGFloat offsetX, CGFloat offsetY) {
    int token = VCamNotifyTokenForName(VCamLiveOffsetsStateName);
    if (token == NOTIFY_TOKEN_INVALID) return;
    union { float f; uint32_t u; } fx, fy;
    fx.f = (float)MAX(-1.0, MIN(1.0, offsetX));
    fy.f = (float)MAX(-1.0, MIN(1.0, offsetY));
    // Bit pattern 0/0 is ambiguous with "unset"; use a tiny epsilon sentinel via
    // tagged high bit in a version nibble — instead publish with +0.0f and a
    // generation bit in unused NaN space. Simpler: OR a validity marker into a
    // separate notify. Use length-style marker on the same token by ensuring
    // at least one float is encoded and a sticky "alive" flag in low bit of a
    // companion is unnecessary if we always publish after first move.
    uint64_t packed = ((uint64_t)fx.u) | (((uint64_t)fy.u) << 32);
    // Mark valid with bit0 of a magic in unused space: set top bit of packed
    // isn't safe for float bits. Use notify state with version in a second token.
    static int sValidToken = NOTIFY_TOKEN_INVALID;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sValidToken = VCamNotifyTokenForName([VCamLiveOffsetsStateName stringByAppendingString:@".valid"]);
    });
    notify_set_state(token, packed);
    if (sValidToken != NOTIFY_TOKEN_INVALID) {
        notify_set_state(sValidToken, 1);
    }
    // Intentionally no notify_post — mediaserverd polls; posting every touch crashes.
}

BOOL VCamReadLiveOffsets(CGFloat *offsetXOut, CGFloat *offsetYOut) {
    int validToken = VCamNotifyTokenForName([VCamLiveOffsetsStateName stringByAppendingString:@".valid"]);
    if (validToken == NOTIFY_TOKEN_INVALID) return NO;
    uint64_t valid = 0;
    if (notify_get_state(validToken, &valid) != NOTIFY_STATUS_OK || valid == 0) return NO;

    int token = VCamNotifyTokenForName(VCamLiveOffsetsStateName);
    if (token == NOTIFY_TOKEN_INVALID) return NO;
    uint64_t packed = 0;
    if (notify_get_state(token, &packed) != NOTIFY_STATUS_OK) return NO;
    union { float f; uint32_t u; } fx, fy;
    fx.u = (uint32_t)(packed & 0xffffffffu);
    fy.u = (uint32_t)((packed >> 32) & 0xffffffffu);
    if (offsetXOut) *offsetXOut = MAX(-1.0, MIN(1.0, (CGFloat)fx.f));
    if (offsetYOut) *offsetYOut = MAX(-1.0, MIN(1.0, (CGFloat)fy.f));
    return YES;
}

id VCamCopySetting(NSString *key) {
    if (key.length == 0) return nil;

    // Fast path for framing offsets used by the joystick every frame.
    if ([key isEqualToString:VCamOffsetXKey] || [key isEqualToString:VCamOffsetYKey]) {
        CGFloat liveX = 0.0;
        CGFloat liveY = 0.0;
        if (VCamReadLiveOffsets(&liveX, &liveY)) {
            return @([key isEqualToString:VCamOffsetXKey] ? liveX : liveY);
        }
    }

    // Darwin first: RootHide can give SpringBoard and mediaserverd different
    // filesystem views, but notify state is process-shared.
    NSString *publishedValue = nil;
    BOOL havePublished = VCamReadPublishedStringSetting(key, &publishedValue);
    id publishedObject = havePublished ? VCamDeserializeSettingValue(key, publishedValue) : nil;

    id diskValue = nil;
    for (NSString *path in VCamPreferencesSearchPaths()) {
        NSDictionary *settings = [NSDictionary dictionaryWithContentsOfFile:path];
        if (![settings isKindOfClass:NSDictionary.class]) continue;
        id value = settings[key];
        if (value) {
            diskValue = value;
            break;
        }
    }

    // Never let an empty Darwin MediaPath hide a valid on-disk selection.
    if ([key isEqualToString:VCamMediaPathKey]) {
        if ([publishedObject isKindOfClass:NSString.class] && [(NSString *)publishedObject length] > 0) return publishedObject;
        if ([diskValue isKindOfClass:NSString.class] && [(NSString *)diskValue length] > 0) return diskValue;
        return nil;
    }

    if (publishedObject != nil) return publishedObject;
    return diskValue;
}

void VCamSetSettingLive(NSString *key, id value) {
    if (key.length == 0) return;
    if ([key isEqualToString:VCamOffsetXKey] || [key isEqualToString:VCamOffsetYKey]) {
        CGFloat x = 0.0;
        CGFloat y = 0.0;
        (void)VCamReadLiveOffsets(&x, &y);
        if ([key isEqualToString:VCamOffsetXKey]) {
            x = [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : 0.0;
        } else {
            y = [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : 0.0;
        }
        VCamPublishLiveOffsets(x, y);
        return;
    }
    // Darwin string publish only — never touch the plist on the hot path.
    VCamPublishStringSetting(key, VCamSerializeSettingValue(key, value));
}

void VCamSetSetting(NSString *key, id value) {
    if (key.length == 0) return;
    if ([key isEqualToString:VCamOffsetXKey] || [key isEqualToString:VCamOffsetYKey]) {
        CGFloat x = 0.0;
        CGFloat y = 0.0;
        (void)VCamReadLiveOffsets(&x, &y);
        if ([key isEqualToString:VCamOffsetXKey]) {
            x = [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : 0.0;
        } else {
            y = [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : 0.0;
        }
        VCamPublishLiveOffsets(x, y);
    } else {
        VCamPublishStringSetting(key, VCamSerializeSettingValue(key, value));
    }

    NSString *path = VCamPreferencesFilePath();
    @synchronized (VCamPreferenceDomain) {
        NSMutableDictionary *settings = [[NSDictionary dictionaryWithContentsOfFile:path] mutableCopy];
        if (!settings) settings = [NSMutableDictionary dictionary];
        if (value) settings[key] = value;
        else [settings removeObjectForKey:key];
        if (VCamEnsurePreferencesDirectory()) {
            BOOL didWrite = [settings writeToFile:path atomically:YES];
            if (didWrite) chmod(path.fileSystemRepresentation, 0666);
            else NSLog(@"[VCam] failed to write shared settings %@", path);
        }
    }
}

void VCamRepublishAllSettings(void) {
    NSDictionary *settings = nil;
    for (NSString *path in VCamPreferencesSearchPaths()) {
        settings = [NSDictionary dictionaryWithContentsOfFile:path];
        if ([settings isKindOfClass:NSDictionary.class] && settings.count > 0) break;
    }
    if (![settings isKindOfClass:NSDictionary.class]) return;
    [settings enumerateKeysAndObjectsUsingBlock:^(NSString *key, id value, BOOL *stop) {
        (void)stop;
        if (![key isKindOfClass:NSString.class]) return;
        VCamPublishStringSetting(key, VCamSerializeSettingValue(key, value));
    }];
}

static void VCamMergePublishedStatus(NSMutableDictionary *status, NSString *processName) {
    if (!status || processName.length == 0) return;
    NSArray<NSString *> *keys = @[
        @"runtimeVersion", @"hookState", @"hookDetail", @"hookAttempts", @"subclassHookCount",
        @"cameraFramesSeen", @"cameraFrameSize", @"cameraHookPath", @"lastCameraPosition",
        @"replacementRendered", @"renderedFrameSize", @"renderError",
        @"mediaState", @"mediaDetail", @"mediaFileAccess", @"mediaSelectionReceived",
        @"mediaSelectionFilename", @"mediaSelectionType", @"replacementEnabled",
        @"videoFramePump", @"videoFrameSize", @"videoPlayerError", @"stillHookState",
        @"cmCapturePath", @"sharedDirectory"
    ];
    for (NSString *key in keys) {
        NSString *published = nil;
        if (!VCamReadPublishedStringSetting(VCamStatusStateName(processName, key), &published)) continue;
        if (published.length == 0) continue;
        if ([key isEqualToString:@"cameraFramesSeen"] || [key isEqualToString:@"replacementRendered"] ||
            [key isEqualToString:@"mediaSelectionReceived"] || [key isEqualToString:@"replacementEnabled"]) {
            status[key] = @([published boolValue]);
        } else if ([key isEqualToString:@"hookAttempts"] || [key isEqualToString:@"subclassHookCount"]) {
            status[key] = @([published integerValue]);
        } else {
            status[key] = published;
        }
    }
}

NSDictionary *VCamCopyRuntimeStatus(void) {
    NSMutableDictionary *daemonStatuses = [NSMutableDictionary dictionary];
    NSDictionary *newestStatus = nil;
    NSDate *newestDate = nil;
    uint64_t now = (uint64_t)time(NULL);

    for (NSString *processName in VCamCameraDaemonNames()) {
        NSMutableDictionary *status = [VCamReadRuntimeStatusForProcess(processName) mutableCopy];
        if (!status) status = [NSMutableDictionary dictionary];
        VCamMergePublishedStatus(status, processName);

        uint64_t heartbeat = VCamReadHeartbeatForProcess(processName);
        BOOL heartbeatCurrent = heartbeat > 0 && now >= heartbeat && (now - heartbeat) <= 8;
        status[@"daemonProcess"] = processName;
        status[@"daemonLoaded"] = @(heartbeatCurrent);
        status[@"heartbeatTimestamp"] = @(heartbeat);
        status[@"heartbeatAgeSeconds"] = heartbeat > 0 && now >= heartbeat ? @(now - heartbeat) : @(-1);
        // Only claim our runtime version when the daemon actually published it.
        if (heartbeatCurrent && !status[@"runtimeVersion"]) {
            status[@"runtimeVersion"] = @"heartbeat-only";
        }
        daemonStatuses[processName] = [status copy];

        NSDate *loadedAt = [status[@"daemonLoadedAt"] isKindOfClass:[NSDate class]] ? status[@"daemonLoadedAt"] : nil;
        BOOL preferThis = NO;
        if (!newestStatus) {
            preferThis = YES;
        } else if (heartbeatCurrent && ![newestStatus[@"daemonLoaded"] boolValue]) {
            preferThis = YES;
        } else if (heartbeatCurrent && loadedAt && (!newestDate || [loadedAt compare:newestDate] == NSOrderedDescending)) {
            preferThis = YES;
        } else if (!heartbeatCurrent && loadedAt && ![newestStatus[@"daemonLoaded"] boolValue] &&
                   (!newestDate || [loadedAt compare:newestDate] == NSOrderedDescending)) {
            preferThis = YES;
        }
        if (preferThis) {
            newestStatus = status;
            newestDate = loadedAt;
        }
    }

    NSMutableDictionary *combined = [newestStatus mutableCopy] ?: [NSMutableDictionary dictionary];
    BOOL anyAlive = NO;
    for (NSDictionary *status in daemonStatuses.allValues) {
        if ([status[@"daemonLoaded"] boolValue]) {
            anyAlive = YES;
            break;
        }
    }
    combined[@"daemonLoaded"] = @(anyAlive);
    combined[@"daemonStatuses"] = [daemonStatuses copy];
    combined[@"sharedDirectory"] = VCamSharedDirectory();
    return [combined copy];
}

void VCamSetRuntimeStatus(NSString *key, id value) {
    if (key.length == 0) return;
    NSString *processName = VCamCurrentDaemonName();
    NSString *path = VCamRuntimeStatusFilePathForProcess(processName);

    // Always mirror important diagnostics over Darwin so SpringBoard can see
    // hookState even when RootHide isolates the status plist path.
    NSString *serialized = nil;
    if ([value isKindOfClass:NSString.class]) serialized = value;
    else if ([value respondsToSelector:@selector(stringValue)]) serialized = [value stringValue];
    else if ([value respondsToSelector:@selector(boolValue)] &&
             ([key isEqualToString:@"cameraFramesSeen"] || [key isEqualToString:@"replacementRendered"] ||
              [key isEqualToString:@"mediaSelectionReceived"] || [key isEqualToString:@"replacementEnabled"])) {
        serialized = [value boolValue] ? @"1" : @"0";
    } else if (value) {
        serialized = [value description];
    } else {
        serialized = @"";
    }
    VCamPublishStringSetting(VCamStatusStateName(processName, key), serialized ?: @"");

    @synchronized (processName) {
        NSMutableDictionary *status = [VCamReadRuntimeStatusForProcess(processName) mutableCopy];
        if (!status) status = [NSMutableDictionary dictionary];
        status[@"daemonProcess"] = processName;
        status[@"runtimeVersion"] = VCamRuntimeVersion;
        status[@"sharedDirectory"] = VCamSharedDirectory();
        id oldValue = status[key];
        if (value && [oldValue isEqual:value]) {
            // Still ensure runtimeVersion / sharedDirectory are on disk.
        } else if (!value && !oldValue) {
            return;
        } else {
            if (value) status[key] = value;
            else [status removeObjectForKey:key];
        }
        if (!VCamEnsureRuntimeStatusDirectory()) return;
        BOOL didWrite = [status writeToFile:path atomically:YES];
        if (didWrite) chmod(path.fileSystemRepresentation, 0666);
        else NSLog(@"[VCam] failed to write runtime status %@", path);
    }
}

void VCamResetRuntimeStatus(void) {
    NSString *processName = VCamCurrentDaemonName();
    NSDictionary *initial = @{
        @"runtimeVersion": VCamRuntimeVersion,
        @"daemonLoaded": @YES,
        @"daemonLoadedAt": [NSDate date],
        @"daemonProcess": processName,
        @"daemonPID": @([[NSProcessInfo processInfo] processIdentifier]),
        @"hookState": @"searching",
        @"cameraFramesSeen": @NO,
        @"mediaState": @"not-checked",
        @"replacementRendered": @NO,
        @"sharedDirectory": VCamSharedDirectory() ?: @""
    };
    NSString *path = VCamRuntimeStatusFilePathForProcess(processName);
    @synchronized (processName) {
        if (VCamEnsureRuntimeStatusDirectory()) {
            BOOL didWrite = [initial writeToFile:path atomically:YES];
            if (didWrite) chmod(path.fileSystemRepresentation, 0666);
            else NSLog(@"[VCam] failed to reset runtime status %@", path);
        }
    }

    VCamPublishStringSetting(VCamStatusStateName(processName, @"runtimeVersion"), VCamRuntimeVersion);
    VCamPublishStringSetting(VCamStatusStateName(processName, @"hookState"), @"searching");
    VCamPublishStringSetting(VCamStatusStateName(processName, @"sharedDirectory"), VCamSharedDirectory() ?: @"");
    VCamPublishStringSetting(VCamStatusStateName(processName, @"cameraFramesSeen"), @"0");
    VCamPublishStringSetting(VCamStatusStateName(processName, @"replacementRendered"), @"0");

    // Publish immediately, then refresh every 2 seconds. A stale state expires
    // after 8 seconds in SpringBoard, so a crashed/restarted daemon is detected.
    VCamPublishHeartbeatForProcess(processName);
    static dispatch_source_t heartbeatTimer;
    static dispatch_once_t timerOnce;
    dispatch_once(&timerOnce, ^{
        heartbeatTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        dispatch_source_set_timer(heartbeatTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                                  2 * NSEC_PER_SEC,
                                  250 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(heartbeatTimer, ^{
            VCamPublishHeartbeatForProcess(processName);
        });
        dispatch_resume(heartbeatTimer);
    });
}

NSString *VCamMediaDirectory(void) {
    // Same shared tmp root LordVCam-style virtual cams use under RootHide.
    return [VCamSharedDirectory() stringByAppendingPathComponent:@"Media"];
}

NSString *VCamEnsureMediaDirectory(NSError **error) {
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    NSString *primary = VCamMediaDirectory();
    if (primary.length) [candidates addObject:primary];
    [candidates addObject:@"/private/var/tmp/VCamStudio/Media"];
    [candidates addObject:@"/var/tmp/VCamStudio/Media"];
    [candidates addObject:@"/var/mobile/Media/VCam/Media"];

    NSError *lastError = nil;
    for (NSString *candidate in candidates) {
        if (!VCamDirectoryIsWritable(candidate)) {
            lastError = [NSError errorWithDomain:@"VCam" code:1 userInfo:@{
                NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Not writable: %@", candidate]
            }];
            continue;
        }
        if (error) *error = nil;
        return candidate;
    }
    if (error) *error = lastError;
    return nil;
}
