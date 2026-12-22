#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, VRMCamBackgroundMode) {
    VRMCamBackgroundModeSolid = 0,
    VRMCamBackgroundModeCustomImage = 1,
    VRMCamBackgroundModeCameraPassthrough = 2
};

typedef NS_ENUM(NSInteger, VRMCamManualExpression) {
    VRMCamManualExpressionAuto = 0,
    VRMCamManualExpressionHappy = 1,
    VRMCamManualExpressionSurprised = 2,
    VRMCamManualExpressionBlink = 3,
    VRMCamManualExpressionMouthOpen = 4
};

extern NSString * const kVRMCamPrefsChangedNotification;
extern const uint64_t kVRMCamMaxModelFileBytes;

@interface VRMCamConfig : NSObject

@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, assign) BOOL onlyFrontCamera;
@property (nonatomic, assign) BOOL showFloatingToggle;
@property (nonatomic, assign) BOOL showStatusHUD;
@property (nonatomic, assign) BOOL mirrorHorizontal;
@property (nonatomic, assign) BOOL enableFaceTracking;
@property (nonatomic, assign) BOOL enableSpringBone;
@property (nonatomic, assign) VRMCamBackgroundMode backgroundMode;
@property (nonatomic, assign) VRMCamManualExpression manualExpression;
@property (nonatomic, copy) NSString *backgroundColorHex;
@property (nonatomic, copy) NSString *selectedModelName;

@property (nonatomic, assign) float modelScale;         // 0.5 .. 1.8, default 1.0
@property (nonatomic, assign) float cameraDistance;     // 0.6 .. 2.6, default 1.35
@property (nonatomic, assign) float cameraOffsetX;      // -0.4 .. 0.4, default 0.0
@property (nonatomic, assign) float cameraHeightOffset; // -0.45 .. 0.45, default 0.0
@property (nonatomic, assign) float modelYawOffset;     // -45 .. 45 deg, default 0.0
@property (nonatomic, assign) float rotationOverride;   // 0=Auto, 1=0, 2=90, 3=180, 4=270

@property (nonatomic, assign) float blinkSensitivity;   // 0.5 .. 2.0, default 1.0
@property (nonatomic, assign) float mouthSensitivity;   // 0.5 .. 2.0, default 1.0
@property (nonatomic, assign) float springBoneStrength; // 0.0 .. 2.0, default 1.0

+ (NSString *)jbRootPath:(NSString *)path;
+ (NSString *)prefsPlistPath;
+ (NSString *)baseStorageDirectory;
+ (NSString *)modelsDirectory;
+ (NSString *)backgroundImagePath;
+ (NSString *)diagnosticLogPath;
+ (NSString *)runtimeStatusPath;
+ (void)ensureDirectoriesExist;

+ (nullable NSString *)sanitizeModelFilename:(NSString *)rawName;
+ (BOOL)validateGLBHeaderAndLimitsAtPath:(NSString *)filePath error:(NSError **)error;
+ (void)appendDiagnosticLog:(NSString *)message;
+ (NSString *)readDiagnosticLog;
+ (void)clearDiagnosticLog;
+ (void)writeRuntimeStatus:(NSDictionary *)status;
+ (nullable NSDictionary *)readRuntimeStatus;

+ (instancetype)loadFromDisk;
- (BOOL)saveToDiskAndNotify:(BOOL)notify;
- (nullable NSString *)exportJSONString;
+ (nullable instancetype)configFromJSONString:(NSString *)jsonStr;

- (nullable NSString *)selectedModelFullPath;
+ (NSArray<NSString *> *)listImportedModelNames;

@end

NS_ASSUME_NONNULL_END
