#import "VRMCamRootListController.h"
#import "VRMCamPrefs.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <sys/stat.h>

@interface PSSpecifier (VRMCamPrivate)
- (void)setValues:(NSArray *)values titles:(NSArray *)titles;
@end

@interface VRMCamRootListController ()
@property (nonatomic, strong) VRMCamConfig *config;
@end

@implementation VRMCamRootListController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"VRMCam 3D镜头";
    [VRMCamConfig ensureDirectoriesExist];
    self.config = [VRMCamConfig loadFromDisk];
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        self.config = [VRMCamConfig loadFromDisk];
        NSMutableArray<PSSpecifier *> *specs = [NSMutableArray array];

        // Group 1: Core Switches
        PSSpecifier *g1 = [PSSpecifier groupSpecifierWithName:@"核心开关"];
        [g1 setProperty:@"开启后，前置镜头将实时渲染导入的 3D VRM 人物；默认保留后置镜头原画面以便扫码/拍摄。" forKey:@"footerText"];
        [specs addObject:g1];

        [specs addObject:[self makeSwitchSpecifier:@"启用 3D 虚拟镜头" key:@"enabled"]];
        [specs addObject:[self makeSwitchSpecifier:@"仅替换前置镜头（后置保持原样）" key:@"onlyFrontCamera"]];
        [specs addObject:[self makeSwitchSpecifier:@"显示悬浮快切胶囊" key:@"showFloatingToggle"]];
        [specs addObject:[self makeSwitchSpecifier:@"悬浮胶囊显示实时 FPS" key:@"showStatusHUD"]];
        [specs addObject:[self makeSwitchSpecifier:@"Vision 实时面捕（眨眼/张嘴/转头）" key:@"enableFaceTracking"]];
        [specs addObject:[self makeSwitchSpecifier:@"SpringBone 头发物理与碰撞" key:@"enableSpringBone"]];
        [specs addObject:[self makeSwitchSpecifier:@"画面水平镜像翻转" key:@"mirrorHorizontal"]];

        // Group 2: VRM Model Import & Management
        NSArray<NSString *> *models = [VRMCamConfig listImportedModelNames];
        NSString *currentModel = self.config.selectedModelName.length > 0 ? self.config.selectedModelName : (models.firstObject ?: @"未导入（使用内置3D测试头模）");
        PSSpecifier *g2 = [PSSpecifier groupSpecifierWithName:@"3D 人物模型（.vrm / .glb）"];
        [g2 setProperty:[NSString stringWithFormat:@"当前模型：%@\n导入时自动校验 GLB 结构与 80MB/30万顶点安全上限，采用临时文件原子替换防止覆盖损坏。", currentModel] forKey:@"footerText"];
        [specs addObject:g2];

        [specs addObject:[self makeButtonSpecifier:@"导入 VRM 模型文件..." action:@selector(importVRMModelTapped)]];

        for (NSString *modelName in models) {
            BOOL isSelected = [modelName isEqualToString:self.config.selectedModelName] ||
                              (self.config.selectedModelName.length == 0 && [modelName isEqualToString:models.firstObject]);
            NSString *fullPath = [[VRMCamConfig modelsDirectory] stringByAppendingPathComponent:modelName];
            NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:fullPath error:nil];
            double sizeMB = [attrs[NSFileSize] doubleValue] / (1024.0 * 1024.0);
            NSString *label = [NSString stringWithFormat:@"%@ %@ (%.1f MB)", isSelected ? @"✓" : @"○", modelName, sizeMB];

            PSSpecifier *mSpec = [self makeButtonSpecifier:label action:@selector(modelRowTapped:)];
            [mSpec setProperty:modelName forKey:@"vrmModelName"];
            [specs addObject:mSpec];
        }

        if (models.count > 0) {
            [specs addObject:[self makeButtonSpecifier:@"删除已导入的模型..." action:@selector(deleteModelTapped)]];
        }

        // Group 3: Background Settings
        PSSpecifier *g3 = [PSSpecifier groupSpecifierWithName:@"背景与表情控制"];
        [specs addObject:g3];

        PSSpecifier *bgModeSpec = [self makeListSpecifier:@"背景模式"
                                                      key:@"backgroundMode"
                                                   values:@[@(0), @(1), @(2)]
                                                   titles:@[@"纯色演播室背景", @"自定义相册图片", @"真实摄像头画面打底"]];
        [specs addObject:bgModeSpec];

        PSSpecifier *bgColorSpec = [self makeListSpecifier:@"纯色背景配色"
                                                       key:@"backgroundColorHex"
                                                    values:@[@"#161925", @"#F5EFE6", @"#0B0B0F", @"#2B1B2E", @"#00B140"]
                                                    titles:@[@"深空蓝（默认）", @"暖米白", @"暗夜黑", @"霓虹紫", @"绿幕绿"]];
        [specs addObject:bgColorSpec];

        BOOL hasBgImg = [[NSFileManager defaultManager] fileExistsAtPath:[VRMCamConfig backgroundImagePath]];
        [specs addObject:[self makeButtonSpecifier:(hasBgImg ? @"更换自定义背景图（已设置）..." : @"从相册选择自定义背景图...")
                                            action:@selector(pickBackgroundImageTapped)]];

        PSSpecifier *expSpec = [self makeListSpecifier:@"表情控制模式"
                                                   key:@"manualExpression"
                                                values:@[@(0), @(1), @(2), @(3), @(4)]
                                                titles:@[@"自动跟随面捕", @"手动：开心微笑", @"手动：惊讶", @"手动：闭眼", @"手动：张嘴"]];
        [specs addObject:expSpec];

        // Group 4: Framing, Orientation & Sensitivity
        PSSpecifier *g4 = [PSSpecifier groupSpecifierWithName:@"镜头、物理与面捕灵敏度"];
        [g4 setProperty:@"如画面横向或倒置，请切换画面输出方向（默认自动适配前置镜头）。" forKey:@"footerText"];
        [specs addObject:g4];

        PSSpecifier *rotSpec = [self makeListSpecifier:@"画面输出方向"
                                                   key:@"rotationOverride"
                                                values:@[@(0.0f), @(1.0f), @(2.0f), @(3.0f), @(4.0f)]
                                                titles:@[@"自动适配（推荐）", @"0°（不旋转）", @"90°", @"180°", @"270°"]];
        [specs addObject:rotSpec];

        [specs addObject:[self makeSliderSpecifier:@"人物缩放倍率" key:@"modelScale" min:0.5f max:1.8f]];
        [specs addObject:[self makeSliderSpecifier:@"镜头距离" key:@"cameraDistance" min:0.6f max:2.6f]];
        [specs addObject:[self makeSliderSpecifier:@"人物左右偏移" key:@"cameraOffsetX" min:-0.4f max:0.4f]];
        [specs addObject:[self makeSliderSpecifier:@"人物上下高度" key:@"cameraHeightOffset" min:-0.45f max:0.45f]];
        [specs addObject:[self makeSliderSpecifier:@"人物水平朝向" key:@"modelYawOffset" min:-45.0f max:45.0f]];
        [specs addObject:[self makeSliderSpecifier:@"眨眼灵敏度" key:@"blinkSensitivity" min:0.5f max:2.0f]];
        [specs addObject:[self makeSliderSpecifier:@"张嘴灵敏度" key:@"mouthSensitivity" min:0.5f max:2.0f]];
        [specs addObject:[self makeSliderSpecifier:@"头发物理强度" key:@"springBoneStrength" min:0.0f max:2.0f]];
        [specs addObject:[self makeButtonSpecifier:@"恢复默认镜头与灵敏度参数" action:@selector(resetFramingTapped)]];

        // Group 5: Diagnostics & Config Backup
        NSDictionary *status = [VRMCamConfig readRuntimeStatus];
        NSString *statusSummary = status
            ? [NSString stringWithFormat:@"最近运行：%.1f FPS | %@x%@ (%@) | 模型：%@",
               [status[@"fps"] floatValue], status[@"width"], status[@"height"], status[@"format"], status[@"model"]]
            : @"最近运行：暂无帧记录（打开视频画面后自动更新）";
        PSSpecifier *g5 = [PSSpecifier groupSpecifierWithName:@"状态诊断与配置备份"];
        [g5 setProperty:statusSummary forKey:@"footerText"];
        [specs addObject:g5];

        [specs addObject:[self makeButtonSpecifier:@"查看运行诊断日志" action:@selector(viewDiagnosticLogTapped)]];
        [specs addObject:[self makeButtonSpecifier:@"导出配置到剪贴板 (JSON)" action:@selector(exportConfigTapped)]];
        [specs addObject:[self makeButtonSpecifier:@"从剪贴板导入配置 (JSON)" action:@selector(importConfigTapped)]];

        _specifiers = specs;
    }
    return _specifiers;
}

- (PSSpecifier *)makeButtonSpecifier:(NSString *)title action:(SEL)action {
    PSSpecifier *spec = [PSSpecifier preferenceSpecifierNamed:title
                                                       target:self
                                                          set:NULL
                                                          get:NULL
                                                       detail:Nil
                                                         cell:PSButtonCell
                                                         edit:Nil];
    spec.buttonAction = action;
    return spec;
}

- (PSSpecifier *)makeSwitchSpecifier:(NSString *)title key:(NSString *)key {
    PSSpecifier *spec = [PSSpecifier preferenceSpecifierNamed:title
                                                       target:self
                                                          set:@selector(setPrefValue:forSpecifier:)
                                                          get:@selector(readPrefValueForSpecifier:)
                                                       detail:Nil
                                                         cell:PSSwitchCell
                                                         edit:Nil];
    [spec setProperty:key forKey:@"key"];
    return spec;
}

- (PSSpecifier *)makeListSpecifier:(NSString *)title key:(NSString *)key values:(NSArray *)values titles:(NSArray *)titles {
    PSSpecifier *spec = [PSSpecifier preferenceSpecifierNamed:title
                                                       target:self
                                                          set:@selector(setPrefValue:forSpecifier:)
                                                          get:@selector(readPrefValueForSpecifier:)
                                                       detail:NSClassFromString(@"PSListItemsController")
                                                         cell:PSLinkListCell
                                                         edit:Nil];
    [spec setProperty:key forKey:@"key"];
    [spec setValues:values titles:titles];
    return spec;
}

- (PSSpecifier *)makeSliderSpecifier:(NSString *)title key:(NSString *)key min:(float)minVal max:(float)maxVal {
    PSSpecifier *spec = [PSSpecifier preferenceSpecifierNamed:title
                                                       target:self
                                                          set:@selector(setPrefValue:forSpecifier:)
                                                          get:@selector(readPrefValueForSpecifier:)
                                                       detail:Nil
                                                         cell:PSSliderCell
                                                         edit:Nil];
    [spec setProperty:key forKey:@"key"];
    [spec setProperty:@(minVal) forKey:@"min"];
    [spec setProperty:@(maxVal) forKey:@"max"];
    [spec setProperty:@YES forKey:@"showValue"];
    return spec;
}

- (id)readPrefValueForSpecifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (!self.config) self.config = [VRMCamConfig loadFromDisk];
    if ([key isEqualToString:@"enabled"]) return @(self.config.enabled);
    if ([key isEqualToString:@"onlyFrontCamera"]) return @(self.config.onlyFrontCamera);
    if ([key isEqualToString:@"showFloatingToggle"]) return @(self.config.showFloatingToggle);
    if ([key isEqualToString:@"showStatusHUD"]) return @(self.config.showStatusHUD);
    if ([key isEqualToString:@"enableFaceTracking"]) return @(self.config.enableFaceTracking);
    if ([key isEqualToString:@"enableSpringBone"]) return @(self.config.enableSpringBone);
    if ([key isEqualToString:@"mirrorHorizontal"]) return @(self.config.mirrorHorizontal);
    if ([key isEqualToString:@"backgroundMode"]) return @(self.config.backgroundMode);
    if ([key isEqualToString:@"manualExpression"]) return @(self.config.manualExpression);
    if ([key isEqualToString:@"backgroundColorHex"]) return self.config.backgroundColorHex ?: @"#161925";
    if ([key isEqualToString:@"rotationOverride"]) return @(self.config.rotationOverride);
    if ([key isEqualToString:@"modelScale"]) return @(self.config.modelScale);
    if ([key isEqualToString:@"cameraDistance"]) return @(self.config.cameraDistance);
    if ([key isEqualToString:@"cameraOffsetX"]) return @(self.config.cameraOffsetX);
    if ([key isEqualToString:@"cameraHeightOffset"]) return @(self.config.cameraHeightOffset);
    if ([key isEqualToString:@"modelYawOffset"]) return @(self.config.modelYawOffset);
    if ([key isEqualToString:@"blinkSensitivity"]) return @(self.config.blinkSensitivity);
    if ([key isEqualToString:@"mouthSensitivity"]) return @(self.config.mouthSensitivity);
    if ([key isEqualToString:@"springBoneStrength"]) return @(self.config.springBoneStrength);
    return nil;
}

- (void)setPrefValue:(id)value forSpecifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (!self.config) self.config = [VRMCamConfig loadFromDisk];
    if ([key isEqualToString:@"enabled"]) self.config.enabled = [value boolValue];
    else if ([key isEqualToString:@"onlyFrontCamera"]) self.config.onlyFrontCamera = [value boolValue];
    else if ([key isEqualToString:@"showFloatingToggle"]) self.config.showFloatingToggle = [value boolValue];
    else if ([key isEqualToString:@"showStatusHUD"]) self.config.showStatusHUD = [value boolValue];
    else if ([key isEqualToString:@"enableFaceTracking"]) self.config.enableFaceTracking = [value boolValue];
    else if ([key isEqualToString:@"enableSpringBone"]) self.config.enableSpringBone = [value boolValue];
    else if ([key isEqualToString:@"mirrorHorizontal"]) self.config.mirrorHorizontal = [value boolValue];
    else if ([key isEqualToString:@"backgroundMode"]) self.config.backgroundMode = (VRMCamBackgroundMode)[value integerValue];
    else if ([key isEqualToString:@"manualExpression"]) self.config.manualExpression = (VRMCamManualExpression)[value integerValue];
    else if ([key isEqualToString:@"backgroundColorHex"]) self.config.backgroundColorHex = [value description];
    else if ([key isEqualToString:@"rotationOverride"]) self.config.rotationOverride = [value floatValue];
    else if ([key isEqualToString:@"modelScale"]) self.config.modelScale = [value floatValue];
    else if ([key isEqualToString:@"cameraDistance"]) self.config.cameraDistance = [value floatValue];
    else if ([key isEqualToString:@"cameraOffsetX"]) self.config.cameraOffsetX = [value floatValue];
    else if ([key isEqualToString:@"cameraHeightOffset"]) self.config.cameraHeightOffset = [value floatValue];
    else if ([key isEqualToString:@"modelYawOffset"]) self.config.modelYawOffset = [value floatValue];
    else if ([key isEqualToString:@"blinkSensitivity"]) self.config.blinkSensitivity = [value floatValue];
    else if ([key isEqualToString:@"mouthSensitivity"]) self.config.mouthSensitivity = [value floatValue];
    else if ([key isEqualToString:@"springBoneStrength"]) self.config.springBoneStrength = [value floatValue];

    [self.config saveToDiskAndNotify:YES];
}

#pragma mark - Safe Atomic Model Import

- (void)importVRMModelTapped {
    NSArray<UTType *> *types = @[UTTypeItem, UTTypeData];
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *srcURL = urls.firstObject;
    if (!srcURL) return;

    BOOL accessed = [srcURL startAccessingSecurityScopedResource];
    NSString *safeName = [VRMCamConfig sanitizeModelFilename:srcURL.lastPathComponent];
    if (safeName.length == 0) {
        if (accessed) [srcURL stopAccessingSecurityScopedResource];
        [self showAlertTitle:@"文件不支持" message:@"请选择有效的 .vrm 或 .glb 文件。"];
        return;
    }

    [VRMCamConfig ensureDirectoriesExist];
    NSString *modelsDir = [VRMCamConfig modelsDirectory];
    NSString *tmpName = [NSString stringWithFormat:@".tmp_%@.vrm", NSUUID.UUID.UUIDString];
    NSString *tmpPath = [modelsDir stringByAppendingPathComponent:tmpName];
    NSString *dstPath = [modelsDir stringByAppendingPathComponent:safeName];

    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *err = nil;
    BOOL copied = [fm copyItemAtURL:srcURL toURL:[NSURL fileURLWithPath:tmpPath] error:&err];
    if (accessed) [srcURL stopAccessingSecurityScopedResource];

    if (!copied) {
        [fm removeItemAtPath:tmpPath error:nil];
        [self showAlertTitle:@"导入失败" message:(err.localizedDescription ?: @"无法读取所选文件")];
        return;
    }

    // Validate GLB structure, size limit, and vertex complexity BEFORE touching any existing model
    NSError *valErr = nil;
    BOOL valid = [VRMCamConfig validateGLBHeaderAndLimitsAtPath:tmpPath error:&valErr];
    if (!valid) {
        [fm removeItemAtPath:tmpPath error:nil];
        [VRMCamConfig appendDiagnosticLog:[NSString stringWithFormat:@"拒绝导入异常模型 %@: %@", safeName, valErr.localizedDescription]];
        [self showAlertTitle:@"模型校验未通过" message:(valErr.localizedDescription ?: @"模型文件损坏或超出安全限制，原有模型未被修改。")];
        return;
    }

    // Atomic replacement so an existing model with the same name is never lost on failure
    NSURL *dstURL = [NSURL fileURLWithPath:dstPath];
    NSURL *tmpURL = [NSURL fileURLWithPath:tmpPath];
    BOOL moved = NO;
    if ([fm fileExistsAtPath:dstPath]) {
        moved = [fm replaceItemAtURL:dstURL withItemAtURL:tmpURL backupItemName:nil options:0 resultingItemURL:nil error:&err];
    } else {
        moved = [fm moveItemAtURL:tmpURL toURL:dstURL error:&err];
    }

    if (moved) {
        chmod(dstPath.UTF8String, 0644);
        self.config.selectedModelName = safeName;
        [self.config saveToDiskAndNotify:YES];
        [VRMCamConfig appendDiagnosticLog:[NSString stringWithFormat:@"成功导入模型: %@", safeName]];
        [self reloadSpecifiers];
        [self showAlertTitle:@"导入成功" message:[NSString stringWithFormat:@"校验通过并已切换为：%@", safeName]];
    } else {
        [fm removeItemAtPath:tmpPath error:nil];
        [self showAlertTitle:@"保存失败" message:(err.localizedDescription ?: @"原子替换失败，原模型未受影响")];
    }
}

- (void)modelRowTapped:(PSSpecifier *)specifier {
    NSString *modelName = [VRMCamConfig sanitizeModelFilename:[specifier propertyForKey:@"vrmModelName"]];
    if (modelName.length == 0) return;
    self.config.selectedModelName = modelName;
    [self.config saveToDiskAndNotify:YES];
    [self reloadSpecifiers];
}

- (void)deleteModelTapped {
    NSArray<NSString *> *models = [VRMCamConfig listImportedModelNames];
    if (models.count == 0) return;

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"选择要删除的模型"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *name in models) {
        [sheet addAction:[UIAlertAction actionWithTitle:name style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *action) {
            NSString *safe = [VRMCamConfig sanitizeModelFilename:name];
            if (safe.length == 0) return;
            NSString *modelsDir = [VRMCamConfig modelsDirectory];
            NSString *full = [modelsDir stringByAppendingPathComponent:safe];
            if (![[full stringByDeletingLastPathComponent] isEqualToString:modelsDir]) return;
            [[NSFileManager defaultManager] removeItemAtPath:full error:nil];
            if ([self.config.selectedModelName isEqualToString:safe]) {
                NSArray<NSString *> *remain = [VRMCamConfig listImportedModelNames];
                self.config.selectedModelName = remain.firstObject ?: @"";
            }
            [self.config saveToDiskAndNotify:YES];
            [self reloadSpecifiers];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    [self presentViewController:sheet animated:YES completion:nil];
}

#pragma mark - Background Photo Picker

- (void)pickBackgroundImageTapped {
    PHPickerConfiguration *pCfg = [[PHPickerConfiguration alloc] init];
    pCfg.selectionLimit = 1;
    pCfg.filter = [PHPickerFilter imagesFilter];
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:pCfg];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    PHPickerResult *res = results.firstObject;
    if (!res || ![res.itemProvider canLoadObjectOfClass:[UIImage class]]) return;

    [res.itemProvider loadObjectOfClass:[UIImage class] completionHandler:^(__kindof id<NSItemProviderReading> object, NSError *error) {
        UIImage *img = (UIImage *)object;
        if (!img) return;
        [VRMCamConfig ensureDirectoriesExist];
        NSData *jpg = UIImageJPEGRepresentation(img, 0.88);
        if (!jpg) return;
        NSString *bgPath = [VRMCamConfig backgroundImagePath];
        BOOL ok = [jpg writeToFile:bgPath atomically:YES];
        if (ok) {
            chmod(bgPath.UTF8String, 0644);
            dispatch_async(dispatch_get_main_queue(), ^{
                self.config.backgroundMode = VRMCamBackgroundModeCustomImage;
                [self.config saveToDiskAndNotify:YES];
                [self reloadSpecifiers];
                [self showAlertTitle:@"背景图已更新" message:@"已切换为自定义相册图片背景。"];
            });
        }
    }];
}

#pragma mark - Reset, Diagnostics & Config Export/Import

- (void)resetFramingTapped {
    self.config.modelScale = 1.0f;
    self.config.cameraDistance = 1.35f;
    self.config.cameraOffsetX = 0.0f;
    self.config.cameraHeightOffset = 0.0f;
    self.config.modelYawOffset = 0.0f;
    self.config.rotationOverride = 0.0f;
    self.config.blinkSensitivity = 1.0f;
    self.config.mouthSensitivity = 1.0f;
    self.config.springBoneStrength = 1.0f;
    self.config.manualExpression = VRMCamManualExpressionAuto;
    [self.config saveToDiskAndNotify:YES];
    [self reloadSpecifiers];
}

- (void)viewDiagnosticLogTapped {
    NSString *logText = [VRMCamConfig readDiagnosticLog];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"运行诊断日志"
                                                                message:logText
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"复制日志" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        UIPasteboard.generalPasteboard.string = logText;
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"清空日志" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
        [VRMCamConfig clearDiagnosticLog];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)exportConfigTapped {
    NSString *json = [self.config exportJSONString];
    if (json.length > 0) {
        UIPasteboard.generalPasteboard.string = json;
        [self showAlertTitle:@"已导出到剪贴板" message:@"当前参数配置已复制为 JSON 文本。"];
    }
}

- (void)importConfigTapped {
    NSString *clip = UIPasteboard.generalPasteboard.string;
    VRMCamConfig *imported = [VRMCamConfig configFromJSONString:clip];
    if (!imported) {
        [self showAlertTitle:@"导入失败" message:@"剪贴板中不是有效的 VRMCam 配置 JSON。"];
        return;
    }
    self.config = imported;
    [self.config saveToDiskAndNotify:YES];
    [self reloadSpecifiers];
    [self showAlertTitle:@"导入成功" message:@"已从剪贴板恢复全部参数配置。"];
}

- (void)showAlertTitle:(NSString *)title message:(NSString *)msg {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

@end
