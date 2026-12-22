#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <ImageIO/ImageIO.h>

NS_ASSUME_NONNULL_BEGIN

typedef struct {
    BOOL hasFace;
    float confidence;
    float headYaw;      // radians, left/right
    float headPitch;    // radians, up/down (fused Vision + geometric)
    float headRoll;     // radians, tilt
    float blinkLeft;    // 0..1
    float blinkRight;   // 0..1
    float mouthOpen;    // 0..1 (aa)
    float mouthRound;   // 0..1 (ou)
    float mouthSmile;   // 0..1 (happy/ee)
    float browRaise;    // 0..1
    float faceOffsetX;  // -1..1 normalized face position in frame (drives torso lean)
    float faceOffsetY;  // -1..1 normalized face position in frame
} VRMFaceState;

@interface VRMFaceTracker : NSObject

- (void)processPixelBuffer:(CVPixelBufferRef)pixelBuffer
               orientation:(CGImagePropertyOrientation)orientation
          blinkSensitivity:(float)blinkSens
          mouthSensitivity:(float)mouthSens;
- (VRMFaceState)currentSmoothedState;

@end

NS_ASSUME_NONNULL_END
