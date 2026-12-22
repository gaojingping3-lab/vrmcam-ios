#import "VRMCamPrefs.h"
#import <dlfcn.h>
#import <sys/stat.h>

NSString * const kVRMCamPrefsChangedNotification = @"com.axs.vrmcam/prefsChanged";
const uint64_t kVRMCamMaxModelFileBytes = 80ULL * 1024ULL * 1024ULL; // 80 MB safety cap

static NSString *VRMCamResolveJBRoot(NSString *path) {
    static const char *(*jbroot_fn)(const char *) = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *handle = dlopen("/usr/lib/libroothide.dylib", RTLD_LAZY);
        if (!handle) {
            handle = dlopen("@rpath/libroothide.dylib", RTLD_LAZY);
        }
        if (handle) {
            jbroot_fn = (const char *(*)(const char *))dlsym(handle, "jbroot");
        }
    });
    if (jbroot_fn) {
        const char *resolved = jbroot_fn(path.UTF8String);
        if (resolved && resolved[0] != '\0') {
            return [NSString stringWithUTF8String:resolved];
        }
    }
    if ([[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb"]) {
        if ([path hasPrefix:@"/"]) {
            return [@"/var/jb" stringByAppendingString:path];
        }
        return [@"/var/jb/" stringByAppendingString:path];
    }
    return path;
}

static float VRMCamClampFloat(float val, float lo, float hi) {
    if (isnan(val) || isinf(val)) return lo;
    return val < lo ? lo : (val > hi ? hi : val);
}

@implementation VRMCamConfig

+ (NSString *)jbRootPath:(NSString *)path {
    return VRMCamResolveJBRoot(path);
}

+ (NSString *)prefsPlistPath {
    return [self jbRootPath:@"/var/mobile/Library/Preferences/com.axs.vrmcam.plist"];
}

+ (NSString *)baseStorageDirectory {
    return [self jbRootPath:@"/var/mobile/Library/Preferences/VRMCam"];
}

+ (NSString *)modelsDirectory {
    return [[self baseStorageDirectory] stringByAppendingPathComponent:@"models"];
}

+ (NSString *)backgroundImagePath {
    return [[self baseStorageDirectory] stringByAppendingPathComponent:@"background.jpg"];
}

+ (NSString *)diagnosticLogPath {
    return [[self baseStorageDirectory] stringByAppendingPathComponent:@"diagnostic.log"];
}

+ (NSString *)runtimeStatusPath {
    return [[self baseStorageDirectory] stringByAppendingPathComponent:@"status.plist"];
}

+ (void)ensureDirectoriesExist {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *base = [self baseStorageDirectory];
    NSString *models = [self modelsDirectory];
    NSDictionary *attrs = @{NSFilePosixPermissions: @(0755)};
    [fm createDirectoryAtPath:base withIntermediateDirectories:YES attributes:attrs error:nil];
    [fm createDirectoryAtPath:models withIntermediateDirectories:YES attributes:attrs error:nil];
    chmod(base.UTF8String, 0755);
    chmod(models.UTF8String, 0755);
}

+ (nullable NSString *)sanitizeModelFilename:(NSString *)rawName {
    if (![rawName isKindOfClass:[NSString class]] || rawName.length == 0) return nil;
    NSString *base = rawName.lastPathComponent;
    if (base.length == 0) return nil;
    // Strip path traversal and control characters
    base = [base stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    base = [base stringByReplacingOccurrencesOfString:@"\\" withString:@"_"];
    base = [base stringByReplacingOccurrencesOfString:@".." withString:@"_"];
    NSCharacterSet *ctrl = [NSCharacterSet controlCharacterSet];
    base = [[base componentsSeparatedByCharactersInSet:ctrl] componentsJoinedByString:@""];
    if ([base hasPrefix:@"."]) {
        base = [@"model_" stringByAppendingString:base];
    }
    NSString *lower = base.lowercaseString;
    if (![lower hasSuffix:@".vrm"] && ![lower hasSuffix:@".glb"]) {
        return nil;
    }
    if (base.length > 120) {
        NSString *ext = [lower hasSuffix:@".vrm"] ? @".vrm" : @".glb";
        base = [[base substringToIndex:110] stringByAppendingString:ext];
    }
    return base;
}

+ (BOOL)validateGLBHeaderAndLimitsAtPath:(NSString *)filePath error:(NSError **)error {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *attrs = [fm attributesOfItemAtPath:filePath error:error];
    if (!attrs) return NO;

    uint64_t fileSize = [attrs[NSFileSize] unsignedLongLongValue];
    if (fileSize < 28) {
        if (error) *error = [NSError errorWithDomain:@"VRMCam" code:2001 userInfo:@{NSLocalizedDescriptionKey: @"文件过小，不是有效的 VRM/GLB 文件"}];
        return NO;
    }
    if (fileSize > kVRMCamMaxModelFileBytes) {
        if (error) *error = [NSError errorWithDomain:@"VRMCam" code:2002 userInfo:@{NSLocalizedDescriptionKey: @"模型文件超过 80MB 安全上限，为避免内存溢出已拒绝导入"}];
        return NO;
    }

    NSData *data = [NSData dataWithContentsOfFile:filePath options:NSDataReadingMappedIfSafe error:error];
    if (!data || data.length < 28) return NO;

    const uint8_t *bytes = (const uint8_t *)data.bytes;
    size_t len = data.length;
    uint32_t magic = 0, version = 0, totalLen = 0;
    memcpy(&magic, bytes, 4);
    memcpy(&version, bytes + 4, 4);
    memcpy(&totalLen, bytes + 8, 4);

    if (magic != 0x46546C67 || version != 2) {
        if (error) *error = [NSError errorWithDomain:@"VRMCam" code:2003 userInfo:@{NSLocalizedDescriptionKey: @"文件头不是标准 glTF 2.0 二进制 (GLB/VRM)"}];
        return NO;
    }
    if (totalLen < 28 || (size_t)totalLen > len) {
        if (error) *error = [NSError errorWithDomain:@"VRMCam" code:2004 userInfo:@{NSLocalizedDescriptionKey: @"GLB 文件长度字段异常，文件可能已损坏"}];
        return NO;
    }

    const uint8_t *jsonPtr = NULL;
    size_t jsonLen = 0;
    BOOL hasBin = NO;
    size_t offset = 12;
    while (offset + 8 <= (size_t)totalLen) {
        uint32_t chunkLen = 0, chunkType = 0;
        memcpy(&chunkLen, bytes + offset, 4);
        memcpy(&chunkType, bytes + offset + 4, 4);
        offset += 8;
        if ((size_t)chunkLen > (size_t)totalLen - offset) {
            if (error) *error = [NSError errorWithDomain:@"VRMCam" code:2005 userInfo:@{NSLocalizedDescriptionKey: @"GLB 数据块越界，文件已截断"}];
            return NO;
        }
        if (chunkType == 0x4E4F534A) {
            jsonPtr = bytes + offset;
            jsonLen = chunkLen;
        } else if (chunkType == 0x004E4942) {
            hasBin = (chunkLen > 0);
        }
        offset += chunkLen;
    }

    if (!jsonPtr || jsonLen == 0 || !hasBin) {
        if (error) *error = [NSError errorWithDomain:@"VRMCam" code:2006 userInfo:@{NSLocalizedDescriptionKey: @"缺少必需的 JSON 或二进制网格块"}];
        return NO;
    }

    NSData *jsonData = [NSData dataWithBytesNoCopy:(void *)jsonPtr length:jsonLen freeWhenDone:NO];
    NSDictionary *gltf = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:error];
    if (![gltf isKindOfClass:[NSDictionary class]]) {
        if (error) *error = [NSError errorWithDomain:@"VRMCam" code:2007 userInfo:@{NSLocalizedDescriptionKey: @"GLB JSON 结构解析失败"}];
        return NO;
    }

    NSArray *nodes = gltf[@"nodes"];
    NSArray *meshes = gltf[@"meshes"];
    if (![meshes isKindOfClass:[NSArray class]] || meshes.count == 0) {
        if (error) *error = [NSError errorWithDomain:@"VRMCam" code:2008 userInfo:@{NSLocalizedDescriptionKey: @"模型不包含任何 3D 网格"}];
        return NO;
    }
    if ([nodes isKindOfClass:[NSArray class]] && nodes.count > 2048) {
        if (error) *error = [NSError errorWithDomain:@"VRMCam" code:2009 userInfo:@{NSLocalizedDescriptionKey: @"模型节点数超过 2048 安全上限"}];
        return NO;
    }

    // Check total vertex count via POSITION accessors
    NSArray *accessors = gltf[@"accessors"];
    uint64_t totalVerts = 0;
    if ([accessors isKindOfClass:[NSArray class]]) {
        for (NSDictionary *m in meshes) {
            NSArray *prims = m[@"primitives"];
            if (![prims isKindOfClass:[NSArray class]]) continue;
            for (NSDictionary *p in prims) {
                NSDictionary *attrs = p[@"attributes"];
                if ([attrs isKindOfClass:[NSDictionary class]] && attrs[@"POSITION"] != nil) {
                    NSInteger idx = [attrs[@"POSITION"] integerValue];
                    if (idx >= 0 && idx < (NSInteger)accessors.count) {
                        totalVerts += [accessors[idx][@"count"] unsignedLongLongValue];
                    }
                }
            }
        }
    }
    if (totalVerts == 0 || totalVerts > 300000) {
        if (error) {
            NSString *msg = [NSString stringWithFormat:@"模型顶点数 (%llu) 异常或超过 300,000 安全上限", totalVerts];
            *error = [NSError errorWithDomain:@"VRMCam" code:2010 userInfo:@{NSLocalizedDescriptionKey: msg}];
        }
        return NO;
    }

    return YES;
}

+ (void)appendDiagnosticLog:(NSString *)message {
    if (message.length == 0) return;
    [self ensureDirectoriesExist];
    NSString *path = [self diagnosticLogPath];
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"HH:mm:ss";
    });
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [fmt stringFromDate:[NSDate date]], message];
    NSString *existing = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] ?: @"";
    NSString *combined = [existing stringByAppendingString:line];
    if (combined.length > 32768) {
        combined = [combined substringFromIndex:(combined.length - 24576)];
    }
    [combined writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    chmod(path.UTF8String, 0644);
}

+ (NSString *)readDiagnosticLog {
    NSString *txt = [NSString stringWithContentsOfFile:[self diagnosticLogPath] encoding:NSUTF8StringEncoding error:nil];
    return txt.length > 0 ? txt : @"暂无诊断日志。";
}

+ (void)clearDiagnosticLog {
    [[NSFileManager defaultManager] removeItemAtPath:[self diagnosticLogPath] error:nil];
}

+ (void)writeRuntimeStatus:(NSDictionary *)status {
    if (![status isKindOfClass:[NSDictionary class]]) return;
    [self ensureDirectoriesExist];
    NSString *path = [self runtimeStatusPath];
    [status writeToFile:path atomically:YES];
    chmod(path.UTF8String, 0644);
}

+ (nullable NSDictionary *)readRuntimeStatus {
    return [NSDictionary dictionaryWithContentsOfFile:[self runtimeStatusPath]];
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _enabled = NO;
        _onlyFrontCamera = YES;
        _showFloatingToggle = YES;
        _showStatusHUD = NO;
        _mirrorHorizontal = NO;
        _enableFaceTracking = YES;
        _enableSpringBone = YES;
        _backgroundMode = VRMCamBackgroundModeSolid;
        _manualExpression = VRMCamManualExpressionAuto;
        _backgroundColorHex = @"#161925";
        _selectedModelName = @"";
        _modelScale = 1.0f;
        _cameraDistance = 1.35f;
        _cameraOffsetX = 0.0f;
        _cameraHeightOffset = 0.0f;
        _modelYawOffset = 0.0f;
        _rotationOverride = 0.0f;
        _blinkSensitivity = 1.0f;
        _mouthSensitivity = 1.0f;
        _springBoneStrength = 1.0f;
    }
    return self;
}

- (NSDictionary *)toDictionary {
    return @{
        @"enabled": @(self.enabled),
        @"onlyFrontCamera": @(self.onlyFrontCamera),
        @"showFloatingToggle": @(self.showFloatingToggle),
        @"showStatusHUD": @(self.showStatusHUD),
        @"mirrorHorizontal": @(self.mirrorHorizontal),
        @"enableFaceTracking": @(self.enableFaceTracking),
        @"enableSpringBone": @(self.enableSpringBone),
        @"backgroundMode": @(self.backgroundMode),
        @"manualExpression": @(self.manualExpression),
        @"backgroundColorHex": self.backgroundColorHex ?: @"#161925",
        @"selectedModelName": self.selectedModelName ?: @"",
        @"modelScale": @(self.modelScale),
        @"cameraDistance": @(self.cameraDistance),
        @"cameraOffsetX": @(self.cameraOffsetX),
        @"cameraHeightOffset": @(self.cameraHeightOffset),
        @"modelYawOffset": @(self.modelYawOffset),
        @"rotationOverride": @(self.rotationOverride),
        @"blinkSensitivity": @(self.blinkSensitivity),
        @"mouthSensitivity": @(self.mouthSensitivity),
        @"springBoneStrength": @(self.springBoneStrength)
    };
}

+ (instancetype)configFromDictionary:(NSDictionary *)dict {
    VRMCamConfig *cfg = [[VRMCamConfig alloc] init];
    if (![dict isKindOfClass:[NSDictionary class]]) return cfg;

    if (dict[@"enabled"] != nil) cfg.enabled = [dict[@"enabled"] boolValue];
    if (dict[@"onlyFrontCamera"] != nil) cfg.onlyFrontCamera = [dict[@"onlyFrontCamera"] boolValue];
    if (dict[@"showFloatingToggle"] != nil) cfg.showFloatingToggle = [dict[@"showFloatingToggle"] boolValue];
    if (dict[@"showStatusHUD"] != nil) cfg.showStatusHUD = [dict[@"showStatusHUD"] boolValue];
    if (dict[@"mirrorHorizontal"] != nil) cfg.mirrorHorizontal = [dict[@"mirrorHorizontal"] boolValue];
    if (dict[@"enableFaceTracking"] != nil) cfg.enableFaceTracking = [dict[@"enableFaceTracking"] boolValue];
    if (dict[@"enableSpringBone"] != nil) cfg.enableSpringBone = [dict[@"enableSpringBone"] boolValue];
    if (dict[@"backgroundMode"] != nil) cfg.backgroundMode = (VRMCamBackgroundMode)[dict[@"backgroundMode"] integerValue];
    if (dict[@"manualExpression"] != nil) cfg.manualExpression = (VRMCamManualExpression)[dict[@"manualExpression"] integerValue];
    if ([dict[@"backgroundColorHex"] isKindOfClass:[NSString class]]) cfg.backgroundColorHex = dict[@"backgroundColorHex"];
    if ([dict[@"selectedModelName"] isKindOfClass:[NSString class]]) {
        NSString *safe = [self sanitizeModelFilename:dict[@"selectedModelName"]];
        cfg.selectedModelName = safe ?: @"";
    }
    if (dict[@"modelScale"] != nil) cfg.modelScale = VRMCamClampFloat([dict[@"modelScale"] floatValue], 0.5f, 1.8f);
    if (dict[@"cameraDistance"] != nil) cfg.cameraDistance = VRMCamClampFloat([dict[@"cameraDistance"] floatValue], 0.6f, 2.6f);
    if (dict[@"cameraOffsetX"] != nil) cfg.cameraOffsetX = VRMCamClampFloat([dict[@"cameraOffsetX"] floatValue], -0.4f, 0.4f);
    if (dict[@"cameraHeightOffset"] != nil) cfg.cameraHeightOffset = VRMCamClampFloat([dict[@"cameraHeightOffset"] floatValue], -0.45f, 0.45f);
    if (dict[@"modelYawOffset"] != nil) cfg.modelYawOffset = VRMCamClampFloat([dict[@"modelYawOffset"] floatValue], -45.0f, 45.0f);
    if (dict[@"rotationOverride"] != nil) cfg.rotationOverride = VRMCamClampFloat([dict[@"rotationOverride"] floatValue], 0.0f, 4.0f);
    if (dict[@"blinkSensitivity"] != nil) cfg.blinkSensitivity = VRMCamClampFloat([dict[@"blinkSensitivity"] floatValue], 0.5f, 2.0f);
    if (dict[@"mouthSensitivity"] != nil) cfg.mouthSensitivity = VRMCamClampFloat([dict[@"mouthSensitivity"] floatValue], 0.5f, 2.0f);
    if (dict[@"springBoneStrength"] != nil) cfg.springBoneStrength = VRMCamClampFloat([dict[@"springBoneStrength"] floatValue], 0.0f, 2.0f);
    return cfg;
}

+ (instancetype)loadFromDisk {
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:[self prefsPlistPath]];
    return [self configFromDictionary:dict];
}

- (BOOL)saveToDiskAndNotify:(BOOL)notify {
    [[self class] ensureDirectoriesExist];
    NSString *path = [[self class] prefsPlistPath];
    BOOL ok = [[self toDictionary] writeToFile:path atomically:YES];
    if (ok) {
        chmod(path.UTF8String, 0644);
        if (notify) {
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                (__bridge CFStringRef)kVRMCamPrefsChangedNotification,
                NULL,
                NULL,
                true
            );
        }
    }
    return ok;
}

- (nullable NSString *)exportJSONString {
    NSData *data = [NSJSONSerialization dataWithJSONObject:[self toDictionary] options:NSJSONWritingPrettyPrinted error:nil];
    if (!data) return nil;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

+ (nullable instancetype)configFromJSONString:(NSString *)jsonStr {
    if (![jsonStr isKindOfClass:[NSString class]] || jsonStr.length == 0) return nil;
    NSData *data = [jsonStr dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) return nil;
    return [self configFromDictionary:obj];
}

- (nullable NSString *)selectedModelFullPath {
    NSString *modelsDir = [[self class] modelsDirectory];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *safe = [[self class] sanitizeModelFilename:self.selectedModelName];
    if (safe.length > 0) {
        NSString *candidate = [modelsDir stringByAppendingPathComponent:safe];
        if ([fm fileExistsAtPath:candidate]) {
            return candidate;
        }
    }
    NSArray<NSString *> *all = [[self class] listImportedModelNames];
    if (all.count > 0) {
        return [modelsDir stringByAppendingPathComponent:all.firstObject];
    }
    return nil;
}

+ (NSArray<NSString *> *)listImportedModelNames {
    NSString *modelsDir = [self modelsDirectory];
    NSArray<NSString *> *items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:modelsDir error:nil];
    NSMutableArray<NSString *> *vrms = [NSMutableArray array];
    for (NSString *name in items) {
        if ([name hasPrefix:@"."]) continue;
        NSString *lower = name.lowercaseString;
        if ([lower hasSuffix:@".vrm"] || [lower hasSuffix:@".glb"]) {
            [vrms addObject:name];
        }
    }
    [vrms sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    return vrms;
}

@end
