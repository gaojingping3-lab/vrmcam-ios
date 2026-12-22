#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import "VRMCamPrefs.h"
#import "VRMFaceTracker.h"

NS_ASSUME_NONNULL_BEGIN

@interface VRMMetalRenderer : NSObject

@property (nonatomic, copy, readonly) NSString *loadedModelDisplayName;
@property (nonatomic, assign, readonly) BOOL hasLoadedVRM;

- (void)applyConfig:(VRMCamConfig *)config;
- (void)triggerActionPreset:(NSInteger)preset;
- (nullable CVPixelBufferRef)renderFrameForSourceBuffer:(CVPixelBufferRef)sourceBuffer
                                              faceState:(VRMFaceState)faceState
                                                 config:(VRMCamConfig *)config CF_RETURNS_RETAINED;

@end

NS_ASSUME_NONNULL_END
