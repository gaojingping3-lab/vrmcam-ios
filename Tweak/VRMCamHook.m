#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <stdatomic.h>

#import "VRMCamPrefs.h"
#import "VRMFaceTracker.h"
#import "VRMMetalRenderer.h"

static VRMCamConfig *gConfig = nil;
static VRMFaceTracker *gFaceTracker = nil;
static VRMMetalRenderer *gRenderer = nil;
static os_unfair_lock gStateLock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock gRenderLock = OS_UNFAIR_LOCK_INIT;
static NSMutableSet<NSString *> *gSwizzledDelegateClasses = nil;
static UIWindow *gOverlayWindow = nil;
static UIButton *gFloatingButton = nil;
static BOOL gNeedsModelReload = YES;
static atomic_bool gAppInBackground = ATOMIC_VAR_INIT(false);

// Rolling FPS & status tracking
static int gFrameCount = 0;
static CFAbsoluteTime gLastFPSTime = 0;
static float gCurrentFPS = 0.0f;
static BOOL gLoggedUnsupportedFmt = NO;

static void VRMCamUpdatePillUI(BOOL enabled, BOOL showPill, BOOL showHUD, float fps) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gOverlayWindow) {
            gOverlayWindow.hidden = !showPill;
            CGFloat targetW = (enabled && showHUD) ? 88.0 : 56.0;
            CGRect f = gOverlayWindow.frame;
            if (fabs(f.size.width - targetW) > 1.0) {
                f.size.width = targetW;
                CGRect screen = UIScreen.mainScreen.bounds;
                if (CGRectGetMaxX(f) > screen.size.width - 8.0) {
                    f.origin.x = screen.size.width - targetW - 8.0;
                }
                gOverlayWindow.frame = f;
                gFloatingButton.frame = CGRectMake(0, 0, targetW, 32.0);
            }
        }
        if (gFloatingButton) {
            NSString *title = enabled
                ? (showHUD ? [NSString stringWithFormat:@"3D %.0ffps", fps] : @"3D开")
                : @"3D关";
            [gFloatingButton setTitle:title forState:UIControlStateNormal];
            gFloatingButton.backgroundColor = enabled
                ? [UIColor colorWithRed:0.18 green:0.75 blue:0.48 alpha:0.88]
                : [UIColor colorWithWhite:0.12 alpha:0.75];
        }
    });
}

static void VRMCamReloadConfig(void) {
    VRMCamConfig *fresh = [VRMCamConfig loadFromDisk];
    os_unfair_lock_lock(&gStateLock);
    gConfig = fresh;
    gNeedsModelReload = YES;
    os_unfair_lock_unlock(&gStateLock);
    VRMCamUpdatePillUI(fresh.enabled, fresh.showFloatingToggle, fresh.showStatusHUD, gCurrentFPS);
}

static void VRMCamDarwinCallback(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    VRMCamReloadConfig();
}

static BOOL VRMCamIsRearCameraConnection(AVCaptureConnection *connection) {
    if (!connection) return NO;
    for (AVCaptureInputPort *port in connection.inputPorts) {
        if ([port.input isKindOfClass:[AVCaptureDeviceInput class]]) {
            AVCaptureDeviceInput *devInput = (AVCaptureDeviceInput *)port.input;
            if (devInput.device.position == AVCaptureDevicePositionBack) {
                return YES;
            }
        }
    }
    return NO;
}

static CMSampleBufferRef VRMCamProcessSampleBuffer(CMSampleBufferRef sampleBuffer, AVCaptureConnection *connection) {
    if (!sampleBuffer) return NULL;
    if (atomic_load(&gAppInBackground)) return NULL;

    CVImageBufferRef imgBuf = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!imgBuf) return NULL;

    VRMCamConfig *cfg = nil;
    BOOL needsReload = NO;
    os_unfair_lock_lock(&gStateLock);
    cfg = gConfig;
    needsReload = gNeedsModelReload;
    if (cfg && cfg.enabled && needsReload) {
        gNeedsModelReload = NO;
    }
    os_unfair_lock_unlock(&gStateLock);

    if (!cfg || !cfg.enabled) {
        return NULL;
    }

    // Respect front-camera-only guard so rear camera (QR scan / filming) remains untouched
    if (cfg.onlyFrontCamera && VRMCamIsRearCameraConnection(connection)) {
        return NULL;
    }

    OSType fmt = CVPixelBufferGetPixelFormatType(imgBuf);
    if (fmt != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange &&
        fmt != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
        fmt != kCVPixelFormatType_32BGRA) {
        if (!gLoggedUnsupportedFmt) {
            gLoggedUnsupportedFmt = YES;
            [VRMCamConfig appendDiagnosticLog:[NSString stringWithFormat:@"跳过不支持的像素格式: 0x%08x", (unsigned int)fmt]];
        }
        return NULL;
    }

    CVPixelBufferRef rendered = NULL;
    NSString *activeModel = @"";
    @try {
        os_unfair_lock_lock(&gRenderLock);
        if (!gFaceTracker) {
            gFaceTracker = [[VRMFaceTracker alloc] init];
        }
        if (!gRenderer) {
            gRenderer = [[VRMMetalRenderer alloc] init];
            needsReload = YES;
        }
        if (needsReload) {
            [gRenderer applyConfig:cfg];
        }

        if (cfg.enableFaceTracking) {
            size_t w = CVPixelBufferGetWidth(imgBuf);
            size_t h = CVPixelBufferGetHeight(imgBuf);
            CGImagePropertyOrientation orient = (w > h) ? kCGImagePropertyOrientationLeftMirrored : kCGImagePropertyOrientationUpMirrored;
            [gFaceTracker processPixelBuffer:imgBuf
                                 orientation:orient
                            blinkSensitivity:cfg.blinkSensitivity
                            mouthSensitivity:cfg.mouthSensitivity];
        }

        VRMFaceState faceState = [gFaceTracker currentSmoothedState];
        rendered = [gRenderer renderFrameForSourceBuffer:imgBuf faceState:faceState config:cfg];
        activeModel = gRenderer.loadedModelDisplayName ?: @"";
        os_unfair_lock_unlock(&gRenderLock);
    } @catch (NSException *ex) {
        os_unfair_lock_unlock(&gRenderLock);
        [VRMCamConfig appendDiagnosticLog:[NSString stringWithFormat:@"渲染异常已自动降级为原画面: %@", ex.reason]];
        return NULL;
    }

    if (!rendered) return NULL;

    // Update rolling FPS & runtime status once per second
    gFrameCount++;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (gLastFPSTime == 0) gLastFPSTime = now;
    if (now - gLastFPSTime >= 1.0) {
        gCurrentFPS = (float)gFrameCount / (float)(now - gLastFPSTime);
        gFrameCount = 0;
        gLastFPSTime = now;
        VRMCamUpdatePillUI(cfg.enabled, cfg.showFloatingToggle, cfg.showStatusHUD, gCurrentFPS);
        size_t w = CVPixelBufferGetWidth(imgBuf);
        size_t h = CVPixelBufferGetHeight(imgBuf);
        [VRMCamConfig writeRuntimeStatus:@{
            @"fps": @(roundf(gCurrentFPS * 10.0f) / 10.0f),
            @"width": @(w),
            @"height": @(h),
            @"format": [NSString stringWithFormat:@"0x%08x", (unsigned int)fmt],
            @"model": activeModel,
            @"updatedAt": @((long long)now)
        }];
    }

    CMVideoFormatDescriptionRef fmtDesc = NULL;
    OSStatus st = CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, rendered, &fmtDesc);
    if (st != noErr || !fmtDesc) {
        CVPixelBufferRelease(rendered);
        return NULL;
    }

    CMSampleTimingInfo timing = kCMTimingInfoInvalid;
    CMSampleBufferGetSampleTimingInfo(sampleBuffer, 0, &timing);

    CMSampleBufferRef newSample = NULL;
    st = CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, rendered, fmtDesc, &timing, &newSample);
    CFRelease(fmtDesc);
    CVPixelBufferRelease(rendered);

    if (st != noErr) {
        return NULL;
    }
    return newSample;
}

static const void *kVRMCamOrigIMPKey = &kVRMCamOrigIMPKey;

static void VRMCamSwizzledCaptureOutput(id self, SEL _cmd, AVCaptureOutput *output, CMSampleBufferRef sampleBuffer, AVCaptureConnection *connection) {
    NSValue *impVal = nil;
    Class c = [self class];
    while (c && !impVal) {
        impVal = objc_getAssociatedObject(c, kVRMCamOrigIMPKey);
        c = class_getSuperclass(c);
    }
    if (!impVal) return;
    void (*origFn)(id, SEL, AVCaptureOutput *, CMSampleBufferRef, AVCaptureConnection *) =
        (void (*)(id, SEL, AVCaptureOutput *, CMSampleBufferRef, AVCaptureConnection *))impVal.pointerValue;
    if (!origFn) return;

    CMSampleBufferRef replaced = VRMCamProcessSampleBuffer(sampleBuffer, connection);
    if (replaced) {
        origFn(self, _cmd, output, replaced, connection);
        CFRelease(replaced);
    } else {
        origFn(self, _cmd, output, sampleBuffer, connection);
    }
}

static void VRMCamEnsureDelegateSwizzled(id delegate) {
    if (!delegate) return;
    Class cls = [delegate class];
    if (!cls) return;
    NSString *clsName = NSStringFromClass(cls);
    if (!clsName) return;

    os_unfair_lock_lock(&gStateLock);
    if (!gSwizzledDelegateClasses) gSwizzledDelegateClasses = [NSMutableSet set];
    if ([gSwizzledDelegateClasses containsObject:clsName]) {
        os_unfair_lock_unlock(&gStateLock);
        return;
    }
    [gSwizzledDelegateClasses addObject:clsName];
    os_unfair_lock_unlock(&gStateLock);

    SEL sel = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;

    IMP origIMP = method_getImplementation(m);
    if (origIMP == (IMP)VRMCamSwizzledCaptureOutput) return;

    objc_setAssociatedObject(cls, kVRMCamOrigIMPKey, [NSValue valueWithPointer:(void *)origIMP], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    BOOL added = class_addMethod(cls, sel, (IMP)VRMCamSwizzledCaptureOutput, method_getTypeEncoding(m));
    if (!added) {
        method_setImplementation(m, (IMP)VRMCamSwizzledCaptureOutput);
    }
}

static void (*gOrigSetSampleBufferDelegate)(id, SEL, id, dispatch_queue_t) = NULL;

static void VRMCamSwizzledSetSampleBufferDelegate(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    if (delegate) {
        VRMCamEnsureDelegateSwizzled(delegate);
    }
    if (gOrigSetSampleBufferDelegate) {
        gOrigSetSampleBufferDelegate(self, _cmd, delegate, queue);
    }
}

@interface VRMCamOverlayHelper : NSObject
+ (instancetype)shared;
- (void)toggleEnabled;
- (void)handlePan:(UIPanGestureRecognizer *)pan;
@end

@implementation VRMCamOverlayHelper

+ (instancetype)shared {
    static VRMCamOverlayHelper *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ inst = [[VRMCamOverlayHelper alloc] init]; });
    return inst;
}

- (void)toggleEnabled {
    os_unfair_lock_lock(&gStateLock);
    if (!gConfig) gConfig = [VRMCamConfig loadFromDisk];
    gConfig.enabled = !gConfig.enabled;
    VRMCamConfig *copyCfg = gConfig;
    gNeedsModelReload = YES;
    os_unfair_lock_unlock(&gStateLock);

    [copyCfg saveToDiskAndNotify:NO];
    VRMCamUpdatePillUI(copyCfg.enabled, copyCfg.showFloatingToggle, copyCfg.showStatusHUD, gCurrentFPS);
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    if (!gOverlayWindow) return;
    CGPoint delta = [pan translationInView:gOverlayWindow.superview];
    CGRect f = gOverlayWindow.frame;
    CGRect screen = UIScreen.mainScreen.bounds;
    f.origin.x = MAX(8.0, MIN(screen.size.width - f.size.width - 8.0, f.origin.x + delta.x));
    f.origin.y = MAX(54.0, MIN(screen.size.height - f.size.height - 40.0, f.origin.y + delta.y));
    gOverlayWindow.frame = f;
    [pan setTranslation:CGPointZero inView:gOverlayWindow.superview];
}

@end

static void VRMCamSetupFloatingToggle(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (gOverlayWindow) return;
        UIWindowScene *activeScene = nil;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]] &&
                scene.activationState == UISceneActivationStateForegroundActive) {
                activeScene = (UIWindowScene *)scene;
                break;
            }
        }
        if (!activeScene) {
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                if ([scene isKindOfClass:[UIWindowScene class]]) {
                    activeScene = (UIWindowScene *)scene;
                    break;
                }
            }
        }
        if (!activeScene) return;

        CGRect bounds = activeScene.coordinateSpace.bounds;
        UIWindow *win = [[UIWindow alloc] initWithWindowScene:activeScene];
        win.frame = CGRectMake(bounds.size.width - 68.0, 128.0, 56.0, 32.0);
        win.windowLevel = UIWindowLevelAlert + 50.0;
        win.backgroundColor = UIColor.clearColor;
        win.rootViewController = [[UIViewController alloc] init];
        win.rootViewController.view.backgroundColor = UIColor.clearColor;

        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        btn.frame = CGRectMake(0, 0, 56.0, 32.0);
        btn.layer.cornerRadius = 16.0;
        btn.layer.borderWidth = 1.0;
        btn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
        btn.titleLabel.font = [UIFont boldSystemFontOfSize:12.0];
        [btn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        [btn addTarget:[VRMCamOverlayHelper shared] action:@selector(toggleEnabled) forControlEvents:UIControlEventTouchUpInside];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:[VRMCamOverlayHelper shared] action:@selector(handlePan:)];
        [btn addGestureRecognizer:pan];

        [win.rootViewController.view addSubview:btn];
        gFloatingButton = btn;
        gOverlayWindow = win;
        BOOL on = gConfig ? gConfig.enabled : NO;
        BOOL show = gConfig ? gConfig.showFloatingToggle : YES;
        BOOL hud = gConfig ? gConfig.showStatusHUD : NO;
        VRMCamUpdatePillUI(on, show, hud, 0.0f);
    });
}

__attribute__((constructor))
static void VRMCamInit(void) {
    @autoreleasepool {
        gConfig = [VRMCamConfig loadFromDisk];

        Class outCls = [AVCaptureVideoDataOutput class];
        SEL setDelSel = @selector(setSampleBufferDelegate:queue:);
        Method m = class_getInstanceMethod(outCls, setDelSel);
        if (m) {
            gOrigSetSampleBufferDelegate = (void (*)(id, SEL, id, dispatch_queue_t))method_getImplementation(m);
            method_setImplementation(m, (IMP)VRMCamSwizzledSetSampleBufferDelegate);
        }

        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            VRMCamDarwinCallback,
            (__bridge CFStringRef)kVRMCamPrefsChangedNotification,
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately
        );

        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *note) {
            atomic_store(&gAppInBackground, false);
            VRMCamSetupFloatingToggle();
        }];

        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillResignActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *note) {
            atomic_store(&gAppInBackground, true);
        }];

        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *note) {
            atomic_store(&gAppInBackground, true);
        }];
    }
}
