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
static UIButton *gAdjustButton = nil;
static UIButton *gActionButton = nil;
static NSInteger gCurrentActionIdx = 0;
static UIWindow *gAdjustWindow = nil;
static BOOL gNeedsModelReload = YES;
static atomic_bool gAppInBackground = ATOMIC_VAR_INIT(false);

// Rolling FPS & status tracking
static int gFrameCount = 0;
static CFAbsoluteTime gLastFPSTime = 0;
static float gCurrentFPS = 0.0f;
static BOOL gLoggedUnsupportedFmt = NO;

static float VRMCamClamp(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static void VRMCamUpdatePillUI(BOOL enabled, BOOL showPill, BOOL showHUD, float fps) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gOverlayWindow) {
            gOverlayWindow.hidden = !showPill;
            CGFloat targetW = (enabled && showHUD) ? 88.0 : 58.0;
            CGFloat targetH = enabled ? 102.0 : 32.0;
            CGRect f = gOverlayWindow.frame;
            if (fabs(f.size.width - targetW) > 1.0 || fabs(f.size.height - targetH) > 1.0) {
                f.size.width = targetW;
                f.size.height = targetH;
                CGRect screen = UIScreen.mainScreen.bounds;
                if (CGRectGetMaxX(f) > screen.size.width - 8.0) {
                    f.origin.x = screen.size.width - targetW - 8.0;
                }
                gOverlayWindow.frame = f;
                gFloatingButton.frame = CGRectMake(0, 0, targetW, 32.0);
                if (gAdjustButton) {
                    gAdjustButton.frame = CGRectMake(0, 36.0, targetW, 30.0);
                }
                if (gActionButton) {
                    gActionButton.frame = CGRectMake(0, 70.0, targetW, 30.0);
                }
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
        if (gAdjustButton) {
            gAdjustButton.hidden = !enabled;
        }
        if (gActionButton) {
            gActionButton.hidden = !enabled;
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

// Floating pill + direct on-screen drag & pinch-to-zoom controller
@interface VRMCamOverlayHelper : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, assign) float pinchStartScale;
+ (instancetype)shared;
- (void)toggleEnabled;
- (void)toggleAdjustMode;
- (void)cycleActionPreset;
- (void)finishAdjustMode;
- (void)resetAdjustPose;
- (void)handlePillPan:(UIPanGestureRecognizer *)pan;
- (void)handleStagePan:(UIPanGestureRecognizer *)pan;
- (void)handleStagePinch:(UIPinchGestureRecognizer *)pinch;
@end

@implementation VRMCamOverlayHelper

+ (instancetype)shared {
    static VRMCamOverlayHelper *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ inst = [[VRMCamOverlayHelper alloc] init]; });
    return inst;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g1 shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)g2 {
    return YES;
}

- (void)toggleEnabled {
    os_unfair_lock_lock(&gStateLock);
    if (!gConfig) gConfig = [VRMCamConfig loadFromDisk];
    gConfig.enabled = !gConfig.enabled;
    VRMCamConfig *copyCfg = gConfig;
    gNeedsModelReload = YES;
    os_unfair_lock_unlock(&gStateLock);

    if (!copyCfg.enabled && gAdjustWindow) {
        gAdjustWindow.hidden = YES;
    }
    [copyCfg saveToDiskAndNotify:NO];
    VRMCamUpdatePillUI(copyCfg.enabled, copyCfg.showFloatingToggle, copyCfg.showStatusHUD, gCurrentFPS);
}

- (void)ensureAdjustWindow {
    if (gAdjustWindow || !gOverlayWindow.windowScene) return;
    UIWindowScene *scene = gOverlayWindow.windowScene;
    CGRect bounds = scene.coordinateSpace.bounds;

    UIWindow *aw = [[UIWindow alloc] initWithWindowScene:scene];
    aw.frame = bounds;
    aw.windowLevel = UIWindowLevelAlert + 40.0;
    aw.backgroundColor = [UIColor colorWithRed:0.0 green:0.0 blue:0.0 alpha:0.06];

    UIViewController *vc = [[UIViewController alloc] init];
    vc.view.backgroundColor = UIColor.clearColor;
    vc.view.layer.borderWidth = 2.0;
    vc.view.layer.borderColor = [UIColor colorWithRed:0.20 green:0.78 blue:0.98 alpha:0.75].CGColor;

    // Top instruction + Done/Reset bar
    UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(14.0, 58.0, bounds.size.width - 28.0, 44.0)];
    bar.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.82];
    bar.layer.cornerRadius = 22.0;

    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(14.0, 0, bar.bounds.size.width - 134.0, 44.0)];
    hint.text = @"单指拖动位置 · 双指捏合缩放";
    hint.textColor = UIColor.whiteColor;
    hint.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    [bar addSubview:hint];

    UIButton *resetBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    resetBtn.frame = CGRectMake(bar.bounds.size.width - 118.0, 7.0, 50.0, 30.0);
    resetBtn.layer.cornerRadius = 15.0;
    resetBtn.backgroundColor = [UIColor colorWithWhite:0.30 alpha:0.9];
    resetBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12.0];
    [resetBtn setTitle:@"重置" forState:UIControlStateNormal];
    [resetBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [resetBtn addTarget:self action:@selector(resetAdjustPose) forControlEvents:UIControlEventTouchUpInside];
    [bar addSubview:resetBtn];

    UIButton *doneBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    doneBtn.frame = CGRectMake(bar.bounds.size.width - 62.0, 7.0, 54.0, 30.0);
    doneBtn.layer.cornerRadius = 15.0;
    doneBtn.backgroundColor = [UIColor colorWithRed:0.18 green:0.75 blue:0.48 alpha:0.95];
    doneBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12.0];
    [doneBtn setTitle:@"完成" forState:UIControlStateNormal];
    [doneBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [doneBtn addTarget:self action:@selector(finishAdjustMode) forControlEvents:UIControlEventTouchUpInside];
    [bar addSubview:doneBtn];

    [vc.view addSubview:bar];

    UIPanGestureRecognizer *stagePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleStagePan:)];
    stagePan.maximumNumberOfTouches = 2;
    stagePan.delegate = self;
    [vc.view addGestureRecognizer:stagePan];

    UIPinchGestureRecognizer *stagePinch = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(handleStagePinch:)];
    stagePinch.delegate = self;
    [vc.view addGestureRecognizer:stagePinch];

    aw.rootViewController = vc;
    aw.hidden = YES;
    gAdjustWindow = aw;
}

- (void)toggleAdjustMode {
    [self ensureAdjustWindow];
    if (!gAdjustWindow) return;
    if (gAdjustWindow.hidden) {
        gAdjustWindow.hidden = NO;
        [gAdjustButton setTitle:@"锁定" forState:UIControlStateNormal];
        gAdjustButton.backgroundColor = [UIColor colorWithRed:0.18 green:0.56 blue:0.96 alpha:0.92];
    } else {
        [self finishAdjustMode];
    }
}

- (void)finishAdjustMode {
    if (gAdjustWindow) gAdjustWindow.hidden = YES;
    if (gAdjustButton) {
        [gAdjustButton setTitle:@"调位" forState:UIControlStateNormal];
        gAdjustButton.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.78];
    }
    os_unfair_lock_lock(&gStateLock);
    VRMCamConfig *copyCfg = gConfig;
    os_unfair_lock_unlock(&gStateLock);
    if (copyCfg) [copyCfg saveToDiskAndNotify:NO];
}

- (void)cycleActionPreset {
    static NSArray<NSString *> *kNames = nil;
    if (!kNames) kNames = @[ @"动作", @"挥手", @"鼓掌", @"思考", @"害羞" ];
    gCurrentActionIdx = (gCurrentActionIdx + 1) % 5;
    NSInteger chosen = gCurrentActionIdx;
    if (gRenderer) {
        [gRenderer triggerActionPreset:chosen];
    }
    if (gActionButton) {
        [gActionButton setTitle:kNames[chosen] forState:UIControlStateNormal];
        gActionButton.backgroundColor = (chosen > 0)
            ? [UIColor colorWithRed:0.88 green:0.42 blue:0.68 alpha:0.90]
            : [UIColor colorWithWhite:0.12 alpha:0.78];
    }
    if (chosen > 0) {
        NSInteger snap = chosen;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (gCurrentActionIdx == snap && gActionButton) {
                gCurrentActionIdx = 0;
                [gActionButton setTitle:@"动作" forState:UIControlStateNormal];
                gActionButton.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.78];
            }
        });
    }
}

- (void)resetAdjustPose {
    os_unfair_lock_lock(&gStateLock);
    if (!gConfig) gConfig = [VRMCamConfig loadFromDisk];
    gConfig.modelScale = 1.0f;
    gConfig.cameraOffsetX = 0.0f;
    gConfig.cameraHeightOffset = 0.0f;
    VRMCamConfig *copyCfg = gConfig;
    os_unfair_lock_unlock(&gStateLock);
    [copyCfg saveToDiskAndNotify:NO];
}

- (void)handleStagePan:(UIPanGestureRecognizer *)pan {
    if (!gAdjustWindow) return;
    CGPoint delta = [pan translationInView:gAdjustWindow];
    [pan setTranslation:CGPointZero inView:gAdjustWindow];

    CGSize sz = gAdjustWindow.bounds.size;
    if (sz.width < 1.0 || sz.height < 1.0) return;

    os_unfair_lock_lock(&gStateLock);
    if (!gConfig) gConfig = [VRMCamConfig loadFromDisk];
    float scaleDiv = MAX(0.4f, gConfig.modelScale);
    float sens = 0.95f / scaleDiv;
    float dx = (float)(delta.x / sz.width) * sens;
    float dy = (float)(delta.y / sz.height) * sens * (float)(sz.height / sz.width);
    if (gConfig.mirrorHorizontal) dx = -dx;
    gConfig.cameraOffsetX = VRMCamClamp(gConfig.cameraOffsetX - dx, -0.8f, 0.8f);
    gConfig.cameraHeightOffset = VRMCamClamp(gConfig.cameraHeightOffset + dy, -0.8f, 0.8f);
    os_unfair_lock_unlock(&gStateLock);
}

- (void)handleStagePinch:(UIPinchGestureRecognizer *)pinch {
    os_unfair_lock_lock(&gStateLock);
    if (!gConfig) gConfig = [VRMCamConfig loadFromDisk];
    if (pinch.state == UIGestureRecognizerStateBegan) {
        self.pinchStartScale = gConfig.modelScale;
    } else if (pinch.state == UIGestureRecognizerStateChanged) {
        float nextScale = self.pinchStartScale * (float)pinch.scale;
        gConfig.modelScale = VRMCamClamp(nextScale, 0.4f, 2.2f);
    }
    os_unfair_lock_unlock(&gStateLock);
}

- (void)handlePillPan:(UIPanGestureRecognizer *)pan {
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
        win.frame = CGRectMake(bounds.size.width - 70.0, 128.0, 58.0, 102.0);
        win.windowLevel = UIWindowLevelAlert + 50.0;
        win.backgroundColor = UIColor.clearColor;
        win.rootViewController = [[UIViewController alloc] init];
        win.rootViewController.view.backgroundColor = UIColor.clearColor;

        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        btn.frame = CGRectMake(0, 0, 58.0, 32.0);
        btn.layer.cornerRadius = 16.0;
        btn.layer.borderWidth = 1.0;
        btn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
        btn.titleLabel.font = [UIFont boldSystemFontOfSize:11.5];
        [btn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        [btn addTarget:[VRMCamOverlayHelper shared] action:@selector(toggleEnabled) forControlEvents:UIControlEventTouchUpInside];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:[VRMCamOverlayHelper shared] action:@selector(handlePillPan:)];
        [btn addGestureRecognizer:pan];

        UIButton *adj = [UIButton buttonWithType:UIButtonTypeCustom];
        adj.frame = CGRectMake(0, 36.0, 58.0, 30.0);
        adj.layer.cornerRadius = 15.0;
        adj.layer.borderWidth = 1.0;
        adj.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.30].CGColor;
        adj.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.78];
        adj.titleLabel.font = [UIFont boldSystemFontOfSize:11.5];
        [adj setTitle:@"调位" forState:UIControlStateNormal];
        [adj setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        [adj addTarget:[VRMCamOverlayHelper shared] action:@selector(toggleAdjustMode) forControlEvents:UIControlEventTouchUpInside];

        UIButton *act = [UIButton buttonWithType:UIButtonTypeCustom];
        act.frame = CGRectMake(0, 70.0, 58.0, 30.0);
        act.layer.cornerRadius = 15.0;
        act.layer.borderWidth = 1.0;
        act.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.30].CGColor;
        act.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.78];
        act.titleLabel.font = [UIFont boldSystemFontOfSize:11.5];
        [act setTitle:@"动作" forState:UIControlStateNormal];
        [act setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        [act addTarget:[VRMCamOverlayHelper shared] action:@selector(cycleActionPreset) forControlEvents:UIControlEventTouchUpInside];

        [win.rootViewController.view addSubview:btn];
        [win.rootViewController.view addSubview:adj];
        [win.rootViewController.view addSubview:act];
        gFloatingButton = btn;
        gAdjustButton = adj;
        gActionButton = act;
        gOverlayWindow = win;
        BOOL on = gConfig ? gConfig.enabled : NO;
        BOOL show = gConfig ? gConfig.showFloatingToggle : YES;
        BOOL hud = gConfig ? gConfig.showStatusHUD : YES;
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
