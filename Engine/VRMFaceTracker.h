#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <ImageIO/ImageIO.h>

NS_ASSUME_NONNULL_BEGIN

typedef struct {
    BOOL hasFace;
    float confidence;
    float headYaw;      // radians, left/right
    float headPitch;    // radians, up/down
    float headRoll;     // radians, tilt
    float blinkLeft;    // 0..1
    float blinkRight;   // 0..1
    float mouthOpen;    // 0..1 (aa)
    float mouthSmile;   // 0..1 (happy/ee)
    float browRaise;    // 0..1
} VRMFaceState;

@interface VRMFaceTracker : NSObject

- (void)processPixelBuffer:(CVPixelBufferRef)pixelBuffer
               orientation:(CGImagePropertyOrientation)orientation
          blinkSensitivity:(float)blinkSens
          mouthSensitivity:(float)mouthSens;
- (VRMFaceState)currentSmoothedState;

@end

NS_ASSUME_NONNULL_END
