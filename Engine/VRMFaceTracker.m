#import "VRMFaceTracker.h"
#import <Vision/Vision.h>
#import <Accelerate/Accelerate.h>
#import <os/lock.h>
#import <math.h>

static inline float vrm_clampf(float v, float lo, float hi) {
    if (isnan(v) || isinf(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

// 2nd-order critically-damped spring (C1 continuous position + velocity, eliminates 15Hz->30fps stair-stepping)
typedef struct {
    float value;
    float velocity;
    BOOL initialized;
} VRMSpringChannel;

static float VRMSmoothDamp(VRMSpringChannel *ch, float target, float smoothTime, float dt) {
    if (!ch->initialized) {
        ch->value = target;
        ch->velocity = 0.0f;
        ch->initialized = YES;
        return target;
    }
    float safeDt = vrm_clampf(dt, 0.004f, 0.05f);
    float st = fmaxf(0.01f, smoothTime);
    float omega = 2.0f / st;
    float x = omega * safeDt;
    float expFactor = 1.0f / (1.0f + x + 0.48f * x * x + 0.235f * x * x * x);
    float change = ch->value - target;
    float temp = (ch->velocity + omega * change) * safeDt;
    ch->velocity = (ch->velocity - omega * temp) * expFactor;
    ch->value = target + (change + temp) * expFactor;
    return ch->value;
}

static void VRMRegionBounds(VNFaceLandmarkRegion2D *region, float *outW, float *outH, float *outCX, float *outCY) {
    if (!region || region.pointCount < 2) {
        *outW = 0; *outH = 0; *outCX = 0.5f; *outCY = 0.5f;
        return;
    }
    const CGPoint *pts = region.normalizedPoints;
    NSUInteger n = region.pointCount;
    float minX = 1e9f, maxX = -1e9f, minY = 1e9f, maxY = -1e9f;
    float sx = 0, sy = 0;
    for (NSUInteger i = 0; i < n; i++) {
        float x = (float)pts[i].x;
        float y = (float)pts[i].y;
        if (x < minX) minX = x;
        if (x > maxX) maxX = x;
        if (y < minY) minY = y;
        if (y > maxY) maxY = y;
        sx += x; sy += y;
    }
    *outW = maxX - minX;
    *outH = maxY - minY;
    *outCX = sx / (float)n;
    *outCY = sy / (float)n;
}

@interface VRMFaceTracker () {
    VRMSpringChannel _fYaw;
    VRMSpringChannel _fPitch;
    VRMSpringChannel _fRoll;
    VRMSpringChannel _fBlinkL;
    VRMSpringChannel _fBlinkR;
    VRMSpringChannel _fMouthOpen;
    VRMSpringChannel _fMouthRound;
    VRMSpringChannel _fMouthSmile;
    VRMSpringChannel _fBrow;
    VRMSpringChannel _fOffX;
    VRMSpringChannel _fOffY;
    CFAbsoluteTime _lastSmoothTime;
    CVPixelBufferRef _smallLumaBuf;
    size_t _smallW;
    size_t _smallH;
}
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
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        _visionQueue = dispatch_queue_create("com.axs.vrmcam.vision", attr);
        _stateLock = OS_UNFAIR_LOCK_INIT;
        _isBusy = NO;
        memset(&_targetState, 0, sizeof(VRMFaceState));
        memset(&_smoothedState, 0, sizeof(VRMFaceState));
        _lastFaceTime = 0;
        _lastSmoothTime = CFAbsoluteTimeGetCurrent();
        _smallLumaBuf = NULL;
        _smallW = 0;
        _smallH = 0;
    }
    return self;
}

- (void)dealloc {
    if (_smallLumaBuf) {
        CVPixelBufferRelease(_smallLumaBuf);
        _smallLumaBuf = NULL;
    }
}

// Downscale NV12 Y-plane to ~320px grayscale via vImage (~0.3ms) so Vision runs 3x-4x faster (~8ms)
- (CVPixelBufferRef)downscaleLumaIfNV12:(CVPixelBufferRef)srcBuf {
    OSType fmt = CVPixelBufferGetPixelFormatType(srcBuf);
    if (fmt != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange &&
        fmt != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
        return srcBuf;
    }
    size_t srcW = CVPixelBufferGetWidthOfPlane(srcBuf, 0);
    size_t srcH = CVPixelBufferGetHeightOfPlane(srcBuf, 0);
    if (srcW <= 360 && srcH <= 360) return srcBuf;

    size_t dstW = (srcW >= srcH) ? 320 : 180;
    size_t dstH = (srcW >= srcH) ? 180 : 320;
    if (!_smallLumaBuf || _smallW != dstW || _smallH != dstH) {
        if (_smallLumaBuf) CVPixelBufferRelease(_smallLumaBuf);
        _smallLumaBuf = NULL;
        CVPixelBufferCreate(kCFAllocatorDefault, dstW, dstH, kCVPixelFormatType_OneComponent8, NULL, &_smallLumaBuf);
        _smallW = dstW;
        _smallH = dstH;
    }
    if (!_smallLumaBuf) return srcBuf;

    CVPixelBufferLockBaseAddress(srcBuf, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(_smallLumaBuf, 0);

    vImage_Buffer srcImg = {
        .data = CVPixelBufferGetBaseAddressOfPlane(srcBuf, 0),
        .height = srcH,
        .width = srcW,
        .rowBytes = CVPixelBufferGetBytesPerRowOfPlane(srcBuf, 0)
    };
    vImage_Buffer dstImg = {
        .data = CVPixelBufferGetBaseAddress(_smallLumaBuf),
        .height = dstH,
        .width = dstW,
        .rowBytes = CVPixelBufferGetBytesPerRow(_smallLumaBuf)
    };
    vImage_Error err = vImageScale_Planar8(&srcImg, &dstImg, NULL, kvImageNoFlags);

    CVPixelBufferUnlockBaseAddress(_smallLumaBuf, 0);
    CVPixelBufferUnlockBaseAddress(srcBuf, kCVPixelBufferLock_ReadOnly);

    return (err == kvImageNoError) ? _smallLumaBuf : srcBuf;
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
            CVPixelBufferRef visionInput = [strongSelf downscaleLumaIfNV12:pixelBuffer];
            VNDetectFaceLandmarksRequest *req = [[VNDetectFaceLandmarksRequest alloc] init];
            req.constellation = VNRequestFaceLandmarksConstellation65Points;
            VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCVPixelBuffer:visionInput
                                                                                      orientation:orientation
                                                                                          options:@{}];
            NSError *err = nil;
            BOOL ok = [handler performRequests:@[req] error:&err];
            VNFaceObservation *face = nil;
            if (ok && req.results.count > 0) {
                CGFloat bestScore = -1.0;
                for (VNFaceObservation *obs in req.results) {
                    if (obs.confidence < 0.45f) continue;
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

                float bbCX = (float)CGRectGetMidX(face.boundingBox);
                float bbCY = (float)CGRectGetMidY(face.boundingBox);
                st.faceOffsetX = vrm_clampf((bbCX - 0.5f) * 2.0f, -1.0f, 1.0f);
                st.faceOffsetY = vrm_clampf((bbCY - 0.5f) * 2.0f, -1.0f, 1.0f);

                float yaw = face.yaw ? face.yaw.floatValue : 0.0f;
                float roll = face.roll ? face.roll.floatValue : 0.0f;
                float pitch = 0.0f;
                BOOL hasNativePitch = NO;
                if (@available(iOS 15.0, *)) {
                    if (face.pitch) {
                        pitch = face.pitch.floatValue;
                        hasNativePitch = YES;
                    }
                }

                VNFaceLandmarks2D *lm = face.landmarks;
                if (lm) {
                    float lW, lH, lCX, lCY, rW, rH, rCX, rCY;
                    VRMRegionBounds(lm.leftEye, &lW, &lH, &lCX, &lCY);
                    VRMRegionBounds(lm.rightEye, &rW, &rH, &rCX, &rCY);

                    float leftEAR = (lW > 1e-4f) ? (lH / lW) : 0.30f;
                    float rightEAR = (rW > 1e-4f) ? (rH / rW) : 0.30f;
                    st.blinkLeft = vrm_clampf(((0.29f - leftEAR) / 0.14f) * bSens, 0.0f, 1.0f);
                    st.blinkRight = vrm_clampf(((0.29f - rightEAR) / 0.14f) * bSens, 0.0f, 1.0f);

                    float nW, nH, nCX, nCY, mW, mH, mCX, mCY;
                    VRMRegionBounds(lm.nose, &nW, &nH, &nCX, &nCY);
                    VRMRegionBounds(lm.outerLips, &mW, &mH, &mCX, &mCY);
                    float eyeY = 0.5f * (lCY + rCY);
                    float eyeToMouth = eyeY - mCY;
                    if (eyeToMouth > 0.05f) {
                        float noseRatio = (eyeY - nCY) / eyeToMouth;
                        float geoPitch = vrm_clampf((noseRatio - 0.46f) * 2.4f, -0.55f, 0.55f);
                        pitch = hasNativePitch ? (pitch * 0.55f + geoPitch * 0.45f) : geoPitch;
                    }

                    float inW = 0, inH = 0, inCX = 0, inCY = 0;
                    if (lm.innerLips && lm.innerLips.pointCount >= 4) {
                        VRMRegionBounds(lm.innerLips, &inW, &inH, &inCX, &inCY);
                        float ratio = (inW > 1e-4f) ? (inH / inW) : 0.0f;
                        st.mouthOpen = vrm_clampf(((ratio - 0.08f) / 0.38f) * mSens, 0.0f, 1.0f);
                        st.mouthRound = vrm_clampf((0.32f - mW) / 0.10f, 0.0f, 1.0f) * st.mouthOpen;
                    } else if (mW > 1e-4f) {
                        float ratio = mH / mW;
                        st.mouthOpen = vrm_clampf(((ratio - 0.27f) / 0.36f) * mSens, 0.0f, 1.0f);
                    }

                    if (mW > 1e-4f) {
                        st.mouthSmile = vrm_clampf((mW - 0.33f) / 0.12f, 0.0f, 1.0f) * (1.0f - 0.35f * st.mouthOpen);
                    }

                    if (lm.leftEyebrow && lm.rightEyebrow) {
                        float lbW, lbH, lbCX, lbCY, rbW, rbH, rbCX, rbCY;
                        VRMRegionBounds(lm.leftEyebrow, &lbW, &lbH, &lbCX, &lbCY);
                        VRMRegionBounds(lm.rightEyebrow, &rbW, &rbH, &rbCX, &rbCY);
                        float browDist = 0.5f * ((lbCY - lCY) + (rbCY - rCY));
                        st.browRaise = vrm_clampf((browDist - 0.105f) / 0.075f, 0.0f, 1.0f);
                    }
                }

                st.headYaw = vrm_clampf(yaw, -0.80f, 0.80f);
                st.headPitch = vrm_clampf(pitch, -0.58f, 0.58f);
                st.headRoll = vrm_clampf(roll, -0.60f, 0.60f);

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
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    float dt = (float)(now - _lastSmoothTime);
    _lastSmoothTime = now;
    if (dt <= 0.001f || dt > 0.1f) dt = 1.0f / 30.0f;

    VRMFaceState target = _targetState;
    BOOL lost = (now - _lastFaceTime > 0.9);
    if (lost) {
        memset(&target, 0, sizeof(VRMFaceState));
        target.hasFace = NO;
    }

    float poseTime  = lost ? 0.45f : 0.095f;
    float blinkTime = lost ? 0.25f : 0.045f;
    float mouthTime = lost ? 0.25f : 0.055f;
    float exprTime  = lost ? 0.35f : 0.11f;
    float leanTime  = lost ? 0.45f : 0.16f;

    _smoothedState.hasFace = target.hasFace;
    _smoothedState.confidence = target.confidence;
    _smoothedState.headYaw = VRMSmoothDamp(&_fYaw, target.headYaw, poseTime, dt);
    _smoothedState.headPitch = VRMSmoothDamp(&_fPitch, target.headPitch, poseTime, dt);
    _smoothedState.headRoll = VRMSmoothDamp(&_fRoll, target.headRoll, poseTime, dt);
    _smoothedState.blinkLeft = VRMSmoothDamp(&_fBlinkL, target.blinkLeft, blinkTime, dt);
    _smoothedState.blinkRight = VRMSmoothDamp(&_fBlinkR, target.blinkRight, blinkTime, dt);
    _smoothedState.mouthOpen = VRMSmoothDamp(&_fMouthOpen, target.mouthOpen, mouthTime, dt);
    _smoothedState.mouthRound = VRMSmoothDamp(&_fMouthRound, target.mouthRound, mouthTime, dt);
    _smoothedState.mouthSmile = VRMSmoothDamp(&_fMouthSmile, target.mouthSmile, exprTime, dt);
    _smoothedState.browRaise = VRMSmoothDamp(&_fBrow, target.browRaise, exprTime, dt);
    _smoothedState.faceOffsetX = VRMSmoothDamp(&_fOffX, target.faceOffsetX, leanTime, dt);
    _smoothedState.faceOffsetY = VRMSmoothDamp(&_fOffY, target.faceOffsetY, leanTime, dt);

    VRMFaceState out = _smoothedState;
    os_unfair_lock_unlock(&_stateLock);
    return out;
}

@end
