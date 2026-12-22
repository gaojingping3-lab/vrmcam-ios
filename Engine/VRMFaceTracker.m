#import "VRMFaceTracker.h"
#import <Vision/Vision.h>
#import <os/lock.h>
#import <math.h>

static inline float vrm_clampf(float v, float lo, float hi) {
    if (isnan(v) || isinf(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float vrm_smooth_step(float cur, float target, float alpha, float maxStep) {
    float next = cur + (target - cur) * alpha;
    float delta = next - cur;
    if (delta > maxStep) next = cur + maxStep;
    else if (delta < -maxStep) next = cur - maxStep;
    return next;
}

static float VRMRegionHeightRatio(VNFaceLandmarkRegion2D *region) {
    if (!region || region.pointCount < 4) return 0.25f;
    const CGPoint *pts = region.normalizedPoints;
    NSUInteger n = region.pointCount;
    float minX = 1e9f, maxX = -1e9f, minY = 1e9f, maxY = -1e9f;
    for (NSUInteger i = 0; i < n; i++) {
        float x = (float)pts[i].x;
        float y = (float)pts[i].y;
        if (x < minX) minX = x;
        if (x > maxX) maxX = x;
        if (y < minY) minY = y;
        if (y > maxY) maxY = y;
    }
    float w = maxX - minX;
    float h = maxY - minY;
    if (w < 1e-4f) return 0.25f;
    return h / w;
}

static float VRMRegionCenterY(VNFaceLandmarkRegion2D *region) {
    if (!region || region.pointCount == 0) return 0.5f;
    const CGPoint *pts = region.normalizedPoints;
    float sum = 0.0f;
    for (NSUInteger i = 0; i < region.pointCount; i++) {
        sum += (float)pts[i].y;
    }
    return sum / (float)region.pointCount;
}

@interface VRMFaceTracker ()
@property (nonatomic, strong) dispatch_queue_t visionQueue;
@property (nonatomic, assign) BOOL isBusy;
@property (nonatomic, assign) os_unfair_lock stateLock;
@property (nonatomic, assign) VRMFaceState targetState;
@property (nonatomic, assign) VRMFaceState smoothedState;
@property (nonatomic, assign) CFAbsoluteTime lastFaceTime;
@end

@implementation VRMFaceTracker

- (instancetype)init {
    self = [super init];
    if (self) {
        _visionQueue = dispatch_queue_create("com.axs.vrmcam.vision", DISPATCH_QUEUE_SERIAL);
        _stateLock = OS_UNFAIR_LOCK_INIT;
        _isBusy = NO;
        memset(&_targetState, 0, sizeof(VRMFaceState));
        memset(&_smoothedState, 0, sizeof(VRMFaceState));
        _lastFaceTime = 0;
    }
    return self;
}

- (void)processPixelBuffer:(CVPixelBufferRef)pixelBuffer
               orientation:(CGImagePropertyOrientation)orientation
          blinkSensitivity:(float)blinkSens
          mouthSensitivity:(float)mouthSens {
    if (!pixelBuffer) return;

    os_unfair_lock_lock(&_stateLock);
    if (_isBusy) {
        os_unfair_lock_unlock(&_stateLock);
        return;
    }
    _isBusy = YES;
    os_unfair_lock_unlock(&_stateLock);

    float bSens = vrm_clampf(blinkSens, 0.5f, 2.0f);
    float mSens = vrm_clampf(mouthSens, 0.5f, 2.0f);

    CVPixelBufferRetain(pixelBuffer);
    __weak typeof(self) weakSelf = self;
    dispatch_async(_visionQueue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            CVPixelBufferRelease(pixelBuffer);
            return;
        }
        @autoreleasepool {
            VNDetectFaceLandmarksRequest *req = [[VNDetectFaceLandmarksRequest alloc] init];
            VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCVPixelBuffer:pixelBuffer
                                                                                      orientation:orientation
                                                                                          options:@{}];
            NSError *err = nil;
            BOOL ok = [handler performRequests:@[req] error:&err];
            VNFaceObservation *face = nil;
            if (ok && req.results.count > 0) {
                CGFloat bestScore = -1.0;
                for (VNFaceObservation *obs in req.results) {
                    if (obs.confidence < 0.55f) continue; // Reject low-confidence low-light false positives
                    CGFloat area = obs.boundingBox.size.width * obs.boundingBox.size.height;
                    CGFloat score = area * (CGFloat)obs.confidence;
                    if (score > bestScore) {
                        bestScore = score;
                        face = obs;
                    }
                }
            }

            if (face) {
                VRMFaceState st;
                memset(&st, 0, sizeof(VRMFaceState));
                st.hasFace = YES;
                st.confidence = face.confidence;

                float yaw = face.yaw ? face.yaw.floatValue : 0.0f;
                float roll = face.roll ? face.roll.floatValue : 0.0f;
                float pitch = 0.0f;
                if (@available(iOS 15.0, *)) {
                    if (face.pitch) {
                        pitch = face.pitch.floatValue;
                    }
                }

                // Soft deadzone in low-confidence frames to suppress jitter
                float jitterScale = (face.confidence < 0.75f) ? 0.75f : 1.0f;
                st.headYaw = vrm_clampf(yaw * jitterScale, -0.75f, 0.75f);
                st.headPitch = vrm_clampf(pitch * jitterScale, -0.55f, 0.55f);
                st.headRoll = vrm_clampf(roll * jitterScale, -0.55f, 0.55f);

                VNFaceLandmarks2D *lm = face.landmarks;
                if (lm) {
                    float leftEAR = VRMRegionHeightRatio(lm.leftEye);
                    float rightEAR = VRMRegionHeightRatio(lm.rightEye);
                    st.blinkLeft = vrm_clampf(((0.28f - leftEAR) / 0.14f) * bSens, 0.0f, 1.0f);
                    st.blinkRight = vrm_clampf(((0.28f - rightEAR) / 0.14f) * bSens, 0.0f, 1.0f);

                    float mouthRatio = 0.0f;
                    if (lm.innerLips && lm.innerLips.pointCount >= 4) {
                        mouthRatio = VRMRegionHeightRatio(lm.innerLips);
                        st.mouthOpen = vrm_clampf(((mouthRatio - 0.09f) / 0.42f) * mSens, 0.0f, 1.0f);
                    } else if (lm.outerLips && lm.outerLips.pointCount >= 4) {
                        mouthRatio = VRMRegionHeightRatio(lm.outerLips);
                        st.mouthOpen = vrm_clampf(((mouthRatio - 0.28f) / 0.38f) * mSens, 0.0f, 1.0f);
                    }

                    if (lm.outerLips && lm.outerLips.pointCount >= 4) {
                        const CGPoint *pts = lm.outerLips.normalizedPoints;
                        float minX = 1e9f, maxX = -1e9f;
                        for (NSUInteger i = 0; i < lm.outerLips.pointCount; i++) {
                            if (pts[i].x < minX) minX = (float)pts[i].x;
                            if (pts[i].x > maxX) maxX = (float)pts[i].x;
                        }
                        float lipWidth = maxX - minX;
                        st.mouthSmile = vrm_clampf((lipWidth - 0.34f) / 0.14f, 0.0f, 1.0f) * (1.0f - 0.4f * st.mouthOpen);
                    }

                    if (lm.leftEyebrow && lm.leftEye && lm.rightEyebrow && lm.rightEye) {
                        float dL = VRMRegionCenterY(lm.leftEyebrow) - VRMRegionCenterY(lm.leftEye);
                        float dR = VRMRegionCenterY(lm.rightEyebrow) - VRMRegionCenterY(lm.rightEye);
                        float avg = 0.5f * (dL + dR);
                        st.browRaise = vrm_clampf((avg - 0.11f) / 0.08f, 0.0f, 1.0f);
                    }
                }

                os_unfair_lock_lock(&strongSelf->_stateLock);
                strongSelf->_targetState = st;
                strongSelf->_lastFaceTime = CFAbsoluteTimeGetCurrent();
                strongSelf->_isBusy = NO;
                os_unfair_lock_unlock(&strongSelf->_stateLock);
            } else {
                os_unfair_lock_lock(&strongSelf->_stateLock);
                strongSelf->_isBusy = NO;
                os_unfair_lock_unlock(&strongSelf->_stateLock);
            }
        }
        CVPixelBufferRelease(pixelBuffer);
    });
}

- (VRMFaceState)currentSmoothedState {
    os_unfair_lock_lock(&_stateLock);
    VRMFaceState target = _targetState;
    CFAbsoluteTime age = CFAbsoluteTimeGetCurrent() - _lastFaceTime;
    BOOL lost = (age > 0.85);
    if (lost) {
        memset(&target, 0, sizeof(VRMFaceState));
        target.hasFace = NO;
    }

    float alphaPose = lost ? 0.08f : 0.26f;
    float alphaBlink = lost ? 0.15f : 0.45f;
    float alphaMouth = lost ? 0.15f : 0.40f;

    // Rate-limited smoothing prevents sudden snapping on noisy tracking frames
    _smoothedState.hasFace = target.hasFace;
    _smoothedState.confidence = target.confidence;
    _smoothedState.headYaw = vrm_smooth_step(_smoothedState.headYaw, target.headYaw, alphaPose, 0.14f);
    _smoothedState.headPitch = vrm_smooth_step(_smoothedState.headPitch, target.headPitch, alphaPose, 0.12f);
    _smoothedState.headRoll = vrm_smooth_step(_smoothedState.headRoll, target.headRoll, alphaPose, 0.12f);
    _smoothedState.blinkLeft = vrm_smooth_step(_smoothedState.blinkLeft, target.blinkLeft, alphaBlink, 0.35f);
    _smoothedState.blinkRight = vrm_smooth_step(_smoothedState.blinkRight, target.blinkRight, alphaBlink, 0.35f);
    _smoothedState.mouthOpen = vrm_smooth_step(_smoothedState.mouthOpen, target.mouthOpen, alphaMouth, 0.30f);
    _smoothedState.mouthSmile = vrm_smooth_step(_smoothedState.mouthSmile, target.mouthSmile, 0.22f, 0.20f);
    _smoothedState.browRaise = vrm_smooth_step(_smoothedState.browRaise, target.browRaise, 0.22f, 0.20f);

    VRMFaceState out = _smoothedState;
    os_unfair_lock_unlock(&_stateLock);
    return out;
}

@end
