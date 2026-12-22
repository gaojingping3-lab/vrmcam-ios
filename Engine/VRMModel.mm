#import "VRMModel.h"
#import "VRMCamPrefs.h"
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <algorithm>
#import <cmath>
#import <cstring>

static simd_float4x4 VRMMakeTRS(simd_float3 t, simd_quatf r, simd_float3 s) {
    simd_float4x4 rotMat = simd_matrix4x4(r);
    simd_float4x4 m = rotMat;
    m.columns[0] *= s.x;
    m.columns[1] *= s.y;
    m.columns[2] *= s.z;
    m.columns[3] = simd_make_float4(t.x, t.y, t.z, 1.0f);
    return m;
}

static void VRMDecomposeMatrix(simd_float4x4 m, simd_float3 &t, simd_quatf &r, simd_float3 &s) {
    t = simd_make_float3(m.columns[3].x, m.columns[3].y, m.columns[3].z);
    simd_float3 c0 = simd_make_float3(m.columns[0].x, m.columns[0].y, m.columns[0].z);
    simd_float3 c1 = simd_make_float3(m.columns[1].x, m.columns[1].y, m.columns[1].z);
    simd_float3 c2 = simd_make_float3(m.columns[2].x, m.columns[2].y, m.columns[2].z);
    s.x = simd_length(c0);
    s.y = simd_length(c1);
    s.z = simd_length(c2);
    if (s.x < 1e-6f) s.x = 1.0f;
    if (s.y < 1e-6f) s.y = 1.0f;
    if (s.z < 1e-6f) s.z = 1.0f;
    simd_float3x3 rot3 = simd_matrix(c0 / s.x, c1 / s.y, c2 / s.z);
    r = simd_quaternion(rot3);
}

static size_t VRMComponentSize(int compType) {
    switch (compType) {
        case 5120: // BYTE
        case 5121: // UNSIGNED_BYTE
            return 1;
        case 5122: // SHORT
        case 5123: // UNSIGNED_SHORT
            return 2;
        case 5125: // UNSIGNED_INT
        case 5126: // FLOAT
            return 4;
        default:
            return 0;
    }
}

static int VRMTypeComponents(NSString *typeStr) {
    if ([typeStr isEqualToString:@"SCALAR"]) return 1;
    if ([typeStr isEqualToString:@"VEC2"]) return 2;
    if ([typeStr isEqualToString:@"VEC3"]) return 3;
    if ([typeStr isEqualToString:@"VEC4"]) return 4;
    if ([typeStr isEqualToString:@"MAT4"]) return 16;
    return 0;
}

struct GLTFAccessorView {
    const uint8_t *ptr = nullptr;
    size_t count = 0;
    size_t stride = 0;
    int componentType = 0;
    int numComponents = 0;
    BOOL normalized = NO;
};

static BOOL VRMResolveAccessor(NSDictionary *gltf,
                               int accessorIndex,
                               const uint8_t *binData,
                               size_t binLength,
                               GLTFAccessorView &out) {
    NSArray *accessors = gltf[@"accessors"];
    NSArray *bufferViews = gltf[@"bufferViews"];
    if (accessorIndex < 0 || accessorIndex >= (int)accessors.count) return NO;
    NSDictionary *acc = accessors[accessorIndex];
    if (acc[@"bufferView"] == nil) return NO;
    int bvIndex = [acc[@"bufferView"] intValue];
    if (bvIndex < 0 || bvIndex >= (int)bufferViews.count) return NO;
    NSDictionary *bv = bufferViews[bvIndex];

    size_t bvOffset = [bv[@"byteOffset"] unsignedLongValue];
    size_t accOffset = [acc[@"byteOffset"] unsignedLongValue];
    size_t count = [acc[@"count"] unsignedLongValue];
    int compType = [acc[@"componentType"] intValue];
    int numComp = VRMTypeComponents(acc[@"type"]);
    size_t elemSize = VRMComponentSize(compType) * (size_t)numComp;
    if (elemSize == 0 || count == 0) return NO;

    size_t stride = bv[@"byteStride"] ? [bv[@"byteStride"] unsignedLongValue] : elemSize;
    if (stride < elemSize) stride = elemSize;

    size_t start = bvOffset + accOffset;
    size_t needed = start + (count - 1) * stride + elemSize;
    if (needed > binLength) return NO;

    out.ptr = binData + start;
    out.count = count;
    out.stride = stride;
    out.componentType = compType;
    out.numComponents = numComp;
    out.normalized = [acc[@"normalized"] boolValue];
    return YES;
}

static float VRMReadFloatComponent(const uint8_t *p, int compType, BOOL normalized) {
    switch (compType) {
        case 5126: { float v; memcpy(&v, p, 4); return v; }
        case 5121: { uint8_t v = *p; return normalized ? (v / 255.0f) : (float)v; }
        case 5123: { uint16_t v; memcpy(&v, p, 2); return normalized ? (v / 65535.0f) : (float)v; }
        case 5120: { int8_t v = *(const int8_t *)p; return normalized ? std::max(v / 127.0f, -1.0f) : (float)v; }
        case 5122: { int16_t v; memcpy(&v, p, 2); return normalized ? std::max(v / 32767.0f, -1.0f) : (float)v; }
        case 5125: { uint32_t v; memcpy(&v, p, 4); return (float)v; }
        default: return 0.0f;
    }
}

static uint32_t VRMReadUintComponent(const uint8_t *p, int compType) {
    switch (compType) {
        case 5121: return (uint32_t)(*p);
        case 5123: { uint16_t v; memcpy(&v, p, 2); return (uint32_t)v; }
        case 5125: { uint32_t v; memcpy(&v, p, 4); return v; }
        default: return 0;
    }
}

static id<MTLTexture> VRMCreateTextureFromImageData(NSData *imgData, id<MTLDevice> device) {
    if (!imgData || imgData.length == 0) return nil;
    UIImage *uiImg = [UIImage imageWithData:imgData];
    if (!uiImg || !uiImg.CGImage) return nil;

    CGImageRef cgImg = uiImg.CGImage;
    size_t w = CGImageGetWidth(cgImg);
    size_t h = CGImageGetHeight(cgImg);
    if (w == 0 || h == 0) return nil;

    // Cap very large 4K textures to 1024px to keep memory safe inside Douyin
    const size_t maxDim = 1024;
    if (w > maxDim || h > maxDim) {
        double scale = (double)maxDim / (double)std::max(w, h);
        w = std::max<size_t>(1, (size_t)(w * scale));
        h = std::max<size_t>(1, (size_t)(h * scale));
    }

    std::vector<uint8_t> rgba(w * h * 4, 0);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(rgba.data(), w, h, 8, w * 4, cs,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return nil;

    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), cgImg);
    CGContextRelease(ctx);

    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                    width:w
                                                                                   height:h
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [device newTextureWithDescriptor:desc];
    if (!tex) return nil;

    [tex replaceRegion:MTLRegionMake2D(0, 0, w, h)
           mipmapLevel:0
             withBytes:rgba.data()
           bytesPerRow:w * 4];
    return tex;
}

static id<MTLTexture> VRMCreateWhite1x1Texture(id<MTLDevice> device) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                    width:1
                                                                                   height:1
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [device newTextureWithDescriptor:desc];
    uint8_t px[4] = {255, 255, 255, 255};
    [tex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:px bytesPerRow:4];
    return tex;
}

static std::string VRMNormalizeExpressionName(NSString *rawName) {
    NSString *lower = rawName.lowercaseString;
    if ([lower isEqualToString:@"blink"] || [lower isEqualToString:@"blink_all"]) return "blink";
    if ([lower isEqualToString:@"blink_l"] || [lower isEqualToString:@"blinkleft"]) return "blinkLeft";
    if ([lower isEqualToString:@"blink_r"] || [lower isEqualToString:@"blinkright"]) return "blinkRight";
    if ([lower isEqualToString:@"a"] || [lower isEqualToString:@"aa"]) return "aa";
    if ([lower isEqualToString:@"i"] || [lower isEqualToString:@"ih"]) return "ih";
    if ([lower isEqualToString:@"u"] || [lower isEqualToString:@"ou"]) return "ou";
    if ([lower isEqualToString:@"e"] || [lower isEqualToString:@"ee"]) return "ee";
    if ([lower isEqualToString:@"o"] || [lower isEqualToString:@"oh"]) return "oh";
    if ([lower isEqualToString:@"joy"] || [lower isEqualToString:@"happy"] || [lower isEqualToString:@"fun"]) return "happy";
    if ([lower isEqualToString:@"surprised"] || [lower isEqualToString:@"surprise"]) return "surprised";
    return std::string(lower.UTF8String);
}

@interface VRMModel ()
@property (nonatomic, strong, readwrite) NSArray<id<MTLTexture>> *textures;
@property (nonatomic, copy, readwrite) NSString *modelName;
@property (nonatomic, assign, readwrite) BOOL isVRM1;
@property (nonatomic, assign, readwrite) simd_float3 headRestWorldPosition;
@property (nonatomic, assign, readwrite) float estimatedHeight;
@end

@implementation VRMModel

+ (nullable instancetype)loadFromFile:(NSString *)filePath device:(id<MTLDevice>)device error:(NSError **)error {
    if (!filePath || !device) return nil;
    if (![VRMCamConfig validateGLBHeaderAndLimitsAtPath:filePath error:error]) {
        return nil;
    }
    NSData *data = [NSData dataWithContentsOfFile:filePath options:NSDataReadingMappedIfSafe error:error];
    if (!data || data.length < 20) return nil;

    const uint8_t *bytes = (const uint8_t *)data.bytes;
    size_t len = data.length;

    uint32_t magic = 0, version = 0, totalLen = 0;
    memcpy(&magic, bytes, 4);
    memcpy(&version, bytes + 4, 4);
    memcpy(&totalLen, bytes + 8, 4);
    if (magic != 0x46546C67 || version != 2) {
        if (error) {
            *error = [NSError errorWithDomain:@"VRMCam" code:1001 userInfo:@{NSLocalizedDescriptionKey: @"Invalid GLB/VRM header"}];
        }
        return nil;
    }

    const uint8_t *jsonPtr = nullptr;
    size_t jsonLen = 0;
    const uint8_t *binPtr = nullptr;
    size_t binLen = 0;

    size_t offset = 12;
    while (offset + 8 <= len) {
        uint32_t chunkLen = 0, chunkType = 0;
        memcpy(&chunkLen, bytes + offset, 4);
        memcpy(&chunkType, bytes + offset + 4, 4);
        offset += 8;
        if (offset + chunkLen > len) break;
        if (chunkType == 0x4E4F534A) { // JSON
            jsonPtr = bytes + offset;
            jsonLen = chunkLen;
        } else if (chunkType == 0x004E4942) { // BIN
            binPtr = bytes + offset;
            binLen = chunkLen;
        }
        offset += chunkLen;
    }

    if (!jsonPtr || !binPtr) {
        if (error) {
            *error = [NSError errorWithDomain:@"VRMCam" code:1002 userInfo:@{NSLocalizedDescriptionKey: @"Missing JSON or BIN chunk"}];
        }
        return nil;
    }

    NSData *jsonData = [NSData dataWithBytesNoCopy:(void *)jsonPtr length:jsonLen freeWhenDone:NO];
    NSDictionary *gltf = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:error];
    if (![gltf isKindOfClass:[NSDictionary class]]) return nil;

    VRMModel *model = [[VRMModel alloc] init];
    model.modelName = filePath.lastPathComponent;

    // 1. Decode embedded images -> MTLTextures
    NSArray *images = gltf[@"images"] ?: @[];
    NSArray *bufferViews = gltf[@"bufferViews"] ?: @[];
    NSMutableArray<id<MTLTexture>> *decodedImages = [NSMutableArray arrayWithCapacity:images.count];
    id<MTLTexture> fallbackWhite = VRMCreateWhite1x1Texture(device);

    for (NSDictionary *imgDict in images) {
        id<MTLTexture> tex = nil;
        if (imgDict[@"bufferView"] != nil) {
            int bvIdx = [imgDict[@"bufferView"] intValue];
            if (bvIdx >= 0 && bvIdx < (int)bufferViews.count) {
                NSDictionary *bv = bufferViews[bvIdx];
                size_t bvOff = [bv[@"byteOffset"] unsignedLongValue];
                size_t bvLen = [bv[@"byteLength"] unsignedLongValue];
                if (bvOff + bvLen <= binLen) {
                    NSData *imgBytes = [NSData dataWithBytesNoCopy:(void *)(binPtr + bvOff) length:bvLen freeWhenDone:NO];
                    tex = VRMCreateTextureFromImageData(imgBytes, device);
                }
            }
        }
        [decodedImages addObject:(tex ?: fallbackWhite)];
    }

    NSArray *texturesArr = gltf[@"textures"] ?: @[];
    NSMutableArray<id<MTLTexture>> *mtlTextures = [NSMutableArray arrayWithCapacity:texturesArr.count + 1];
    for (NSDictionary *tDict in texturesArr) {
        int srcIdx = tDict[@"source"] != nil ? [tDict[@"source"] intValue] : -1;
        if (srcIdx >= 0 && srcIdx < (int)decodedImages.count) {
            [mtlTextures addObject:decodedImages[srcIdx]];
        } else {
            [mtlTextures addObject:fallbackWhite];
        }
    }
    if (mtlTextures.count == 0) {
        [mtlTextures addObject:fallbackWhite];
    }
    model.textures = mtlTextures;

    // 2. Materials
    NSArray *matsArr = gltf[@"materials"] ?: @[];
    model->materials.resize(matsArr.count);
    for (NSUInteger i = 0; i < matsArr.count; i++) {
        NSDictionary *mDict = matsArr[i];
        VRMMaterial mat;
        NSDictionary *pbr = mDict[@"pbrMetallicRoughness"];
        if ([pbr isKindOfClass:[NSDictionary class]]) {
            NSArray *bcf = pbr[@"baseColorFactor"];
            if ([bcf isKindOfClass:[NSArray class]] && bcf.count >= 4) {
                mat.baseColorFactor = simd_make_float4([bcf[0] floatValue], [bcf[1] floatValue], [bcf[2] floatValue], [bcf[3] floatValue]);
            }
            NSDictionary *bct = pbr[@"baseColorTexture"];
            if ([bct isKindOfClass:[NSDictionary class]] && bct[@"index"] != nil) {
                mat.baseColorTextureIndex = [bct[@"index"] intValue];
            }
        }
        // VRM 1.0 MToon shadeColorFactor
        NSDictionary *mtoon1 = mDict[@"extensions"][@"VRMC_materials_mtoon"];
        if ([mtoon1 isKindOfClass:[NSDictionary class]]) {
            NSArray *scf = mtoon1[@"shadeColorFactor"];
            if ([scf isKindOfClass:[NSArray class]] && scf.count >= 3) {
                mat.shadeColorFactor = simd_make_float4([scf[0] floatValue], [scf[1] floatValue], [scf[2] floatValue], 1.0f);
            }
        }
        NSString *alphaMode = mDict[@"alphaMode"];
        if ([alphaMode isEqualToString:@"MASK"]) mat.alphaMode = 1;
        else if ([alphaMode isEqualToString:@"BLEND"]) mat.alphaMode = 2;
        else mat.alphaMode = 0;

        if (mDict[@"alphaCutoff"] != nil) mat.alphaCutoff = [mDict[@"alphaCutoff"] floatValue];
        if (mDict[@"doubleSided"] != nil) mat.doubleSided = [mDict[@"doubleSided"] boolValue];
        model->materials[i] = mat;
    }

    // 3. Nodes
    NSArray *nodesArr = gltf[@"nodes"] ?: @[];
    model->nodes.resize(nodesArr.count);
    for (NSUInteger i = 0; i < nodesArr.count; i++) {
        NSDictionary *nDict = nodesArr[i];
        VRMNode node;
        if ([nDict[@"name"] isKindOfClass:[NSString class]]) {
            node.name = std::string([nDict[@"name"] UTF8String]);
        }
        if (nDict[@"mesh"] != nil) node.meshIndex = [nDict[@"mesh"] intValue];
        if (nDict[@"skin"] != nil) node.skinIndex = [nDict[@"skin"] intValue];

        NSArray *matrixArr = nDict[@"matrix"];
        if ([matrixArr isKindOfClass:[NSArray class]] && matrixArr.count == 16) {
            simd_float4x4 m;
            for (int c = 0; c < 4; c++) {
                m.columns[c] = simd_make_float4(
                    [matrixArr[c * 4 + 0] floatValue],
                    [matrixArr[c * 4 + 1] floatValue],
                    [matrixArr[c * 4 + 2] floatValue],
                    [matrixArr[c * 4 + 3] floatValue]
                );
            }
            VRMDecomposeMatrix(m, node.baseTranslation, node.baseRotation, node.baseScale);
        } else {
            NSArray *tr = nDict[@"translation"];
            if ([tr isKindOfClass:[NSArray class]] && tr.count >= 3) {
                node.baseTranslation = simd_make_float3([tr[0] floatValue], [tr[1] floatValue], [tr[2] floatValue]);
            }
            NSArray *rot = nDict[@"rotation"];
            if ([rot isKindOfClass:[NSArray class]] && rot.count >= 4) {
                node.baseRotation = simd_normalize(simd_quaternion([rot[0] floatValue], [rot[1] floatValue], [rot[2] floatValue], [rot[3] floatValue]));
            }
            NSArray *sc = nDict[@"scale"];
            if ([sc isKindOfClass:[NSArray class]] && sc.count >= 3) {
                node.baseScale = simd_make_float3([sc[0] floatValue], [sc[1] floatValue], [sc[2] floatValue]);
            }
        }
        node.translation = node.baseTranslation;
        node.rotation = node.baseRotation;
        node.scale = node.baseScale;

        NSArray *children = nDict[@"children"];
        if ([children isKindOfClass:[NSArray class]]) {
            for (NSNumber *ch in children) {
                int ci = ch.intValue;
                if (ci >= 0 && ci < (int)nodesArr.count) {
                    node.children.push_back(ci);
                }
            }
        }
        model->nodes[i] = std::move(node);
    }

    for (size_t i = 0; i < model->nodes.size(); i++) {
        for (int ch : model->nodes[i].children) {
            model->nodes[ch].parent = (int)i;
        }
    }

    // Build cycle-safe topological order (0=unvisited, 1=visiting, 2=visited)
    std::vector<uint8_t> visited(model->nodes.size(), 0);
    std::function<void(int)> dfs = [&](int idx) {
        if (idx < 0 || idx >= (int)model->nodes.size() || visited[idx] != 0) return;
        visited[idx] = 1;
        model->nodeOrder.push_back(idx);
        for (int ch : model->nodes[idx].children) {
            if (ch >= 0 && ch < (int)model->nodes.size() && visited[ch] == 0) {
                dfs(ch);
            }
        }
        visited[idx] = 2;
    };
    for (size_t i = 0; i < model->nodes.size(); i++) {
        if (model->nodes[i].parent == -1) dfs((int)i);
    }
    for (size_t i = 0; i < model->nodes.size(); i++) {
        if (!visited[i]) dfs((int)i);
    }

    // 4. Skins
    NSArray *skinsArr = gltf[@"skins"] ?: @[];
    model->skins.resize(skinsArr.count);
    for (NSUInteger i = 0; i < skinsArr.count; i++) {
        NSDictionary *sDict = skinsArr[i];
        VRMSkin skin;
        NSArray *joints = sDict[@"joints"] ?: @[];
        for (NSNumber *j in joints) skin.joints.push_back(j.intValue);
        skin.inverseBindMatrices.resize(skin.joints.size(), matrix_identity_float4x4);

        if (sDict[@"inverseBindMatrices"] != nil) {
            GLTFAccessorView ibmView;
            if (VRMResolveAccessor(gltf, [sDict[@"inverseBindMatrices"] intValue], binPtr, binLen, ibmView) &&
                ibmView.numComponents == 16 && ibmView.componentType == 5126) {
                size_t cnt = std::min(ibmView.count, skin.joints.size());
                for (size_t j = 0; j < cnt; j++) {
                    const float *f = (const float *)(ibmView.ptr + j * ibmView.stride);
                    simd_float4x4 m;
                    for (int c = 0; c < 4; c++) {
                        m.columns[c] = simd_make_float4(f[c*4+0], f[c*4+1], f[c*4+2], f[c*4+3]);
                    }
                    skin.inverseBindMatrices[j] = m;
                }
            }
        }
        model->skins[i] = std::move(skin);
    }

    // 5. Meshes & Primitives (with Morph Targets)
    NSArray *meshesArr = gltf[@"meshes"] ?: @[];
    float minY = 1e9f, maxY = -1e9f;

    for (NSUInteger mIdx = 0; mIdx < meshesArr.count; mIdx++) {
        NSDictionary *meshDict = meshesArr[mIdx];
        NSArray *prims = meshDict[@"primitives"] ?: @[];
        for (NSDictionary *pDict in prims) {
            int mode = pDict[@"mode"] != nil ? [pDict[@"mode"] intValue] : 4;
            if (mode != 4) continue; // triangles only

            NSDictionary *attrs = pDict[@"attributes"];
            if (![attrs isKindOfClass:[NSDictionary class]] || attrs[@"POSITION"] == nil) continue;

            GLTFAccessorView posView;
            if (!VRMResolveAccessor(gltf, [attrs[@"POSITION"] intValue], binPtr, binLen, posView) || posView.numComponents < 3) {
                continue;
            }

            VRMPrimitive prim;
            prim.meshIndex = (int)mIdx;
            prim.materialIndex = pDict[@"material"] != nil ? [pDict[@"material"] intValue] : -1;
            prim.baseVertices.resize(posView.count);

            for (size_t v = 0; v < posView.count; v++) {
                const uint8_t *p = posView.ptr + v * posView.stride;
                size_t cs = VRMComponentSize(posView.componentType);
                float x = VRMReadFloatComponent(p + 0 * cs, posView.componentType, posView.normalized);
                float y = VRMReadFloatComponent(p + 1 * cs, posView.componentType, posView.normalized);
                float z = VRMReadFloatComponent(p + 2 * cs, posView.componentType, posView.normalized);
                prim.baseVertices[v].position = simd_make_float3(x, y, z);
                prim.baseVertices[v].normal = simd_make_float3(0, 1, 0);
                prim.baseVertices[v].uv = simd_make_float2(0, 0);
                prim.baseVertices[v].joints = simd_make_ushort4(0, 0, 0, 0);
                prim.baseVertices[v].weights = simd_make_float4(1, 0, 0, 0);
                if (y < minY) minY = y;
                if (y > maxY) maxY = y;
            }

            if (attrs[@"NORMAL"] != nil) {
                GLTFAccessorView nView;
                if (VRMResolveAccessor(gltf, [attrs[@"NORMAL"] intValue], binPtr, binLen, nView) && nView.count == posView.count) {
                    size_t cs = VRMComponentSize(nView.componentType);
                    for (size_t v = 0; v < nView.count; v++) {
                        const uint8_t *p = nView.ptr + v * nView.stride;
                        prim.baseVertices[v].normal = simd_make_float3(
                            VRMReadFloatComponent(p + 0 * cs, nView.componentType, nView.normalized),
                            VRMReadFloatComponent(p + 1 * cs, nView.componentType, nView.normalized),
                            VRMReadFloatComponent(p + 2 * cs, nView.componentType, nView.normalized)
                        );
                    }
                }
            }

            if (attrs[@"TEXCOORD_0"] != nil) {
                GLTFAccessorView uvView;
                if (VRMResolveAccessor(gltf, [attrs[@"TEXCOORD_0"] intValue], binPtr, binLen, uvView) && uvView.count == posView.count) {
                    size_t cs = VRMComponentSize(uvView.componentType);
                    for (size_t v = 0; v < uvView.count; v++) {
                        const uint8_t *p = uvView.ptr + v * uvView.stride;
                        prim.baseVertices[v].uv = simd_make_float2(
                            VRMReadFloatComponent(p + 0 * cs, uvView.componentType, uvView.normalized),
                            VRMReadFloatComponent(p + 1 * cs, uvView.componentType, uvView.normalized)
                        );
                    }
                }
            }

            if (attrs[@"JOINTS_0"] != nil && attrs[@"WEIGHTS_0"] != nil) {
                GLTFAccessorView jView, wView;
                if (VRMResolveAccessor(gltf, [attrs[@"JOINTS_0"] intValue], binPtr, binLen, jView) &&
                    VRMResolveAccessor(gltf, [attrs[@"WEIGHTS_0"] intValue], binPtr, binLen, wView) &&
                    jView.count == posView.count && wView.count == posView.count) {
                    size_t jcs = VRMComponentSize(jView.componentType);
                    size_t wcs = VRMComponentSize(wView.componentType);
                    for (size_t v = 0; v < posView.count; v++) {
                        const uint8_t *jp = jView.ptr + v * jView.stride;
                        const uint8_t *wp = wView.ptr + v * wView.stride;
                        prim.baseVertices[v].joints = simd_make_ushort4(
                            (uint16_t)VRMReadUintComponent(jp + 0 * jcs, jView.componentType),
                            (uint16_t)VRMReadUintComponent(jp + 1 * jcs, jView.componentType),
                            (uint16_t)VRMReadUintComponent(jp + 2 * jcs, jView.componentType),
                            (uint16_t)VRMReadUintComponent(jp + 3 * jcs, jView.componentType)
                        );
                        float w0 = VRMReadFloatComponent(wp + 0 * wcs, wView.componentType, wView.normalized);
                        float w1 = VRMReadFloatComponent(wp + 1 * wcs, wView.componentType, wView.normalized);
                        float w2 = VRMReadFloatComponent(wp + 2 * wcs, wView.componentType, wView.normalized);
                        float w3 = VRMReadFloatComponent(wp + 3 * wcs, wView.componentType, wView.normalized);
                        float sum = w0 + w1 + w2 + w3;
                        if (sum > 1e-5f) {
                            prim.baseVertices[v].weights = simd_make_float4(w0 / sum, w1 / sum, w2 / sum, w3 / sum);
                        }
                    }
                }
            }

            simd_float3 cSum = simd_make_float3(0, 0, 0);
            for (const auto &vx : prim.baseVertices) cSum += vx.position;
            if (!prim.baseVertices.empty()) prim.localCenter = cSum / (float)prim.baseVertices.size();

            uint32_t maxVertIdx = (uint32_t)prim.baseVertices.size();
            if (pDict[@"indices"] != nil) {
                GLTFAccessorView idxView;
                if (VRMResolveAccessor(gltf, [pDict[@"indices"] intValue], binPtr, binLen, idxView)) {
                    size_t safeCnt = std::min<size_t>(idxView.count, 500000);
                    prim.indices.resize(safeCnt);
                    for (size_t k = 0; k < safeCnt; k++) {
                        uint32_t idxVal = VRMReadUintComponent(idxView.ptr + k * idxView.stride, idxView.componentType);
                        prim.indices[k] = (idxVal < maxVertIdx) ? idxVal : 0;
                    }
                }
            } else {
                prim.indices.resize(posView.count);
                for (size_t k = 0; k < posView.count; k++) prim.indices[k] = (uint32_t)k;
            }

            // Morph targets
            NSArray *targets = pDict[@"targets"];
            if ([targets isKindOfClass:[NSArray class]] && targets.count > 0) {
                prim.morphTargets.resize(targets.count);
                for (NSUInteger t = 0; t < targets.count; t++) {
                    NSDictionary *tDict = targets[t];
                    if (tDict[@"POSITION"] != nil) {
                        GLTFAccessorView tPos;
                        if (VRMResolveAccessor(gltf, [tDict[@"POSITION"] intValue], binPtr, binLen, tPos) &&
                            tPos.count == posView.count) {
                            prim.morphTargets[t].positionDeltas.resize(tPos.count);
                            size_t cs = VRMComponentSize(tPos.componentType);
                            for (size_t v = 0; v < tPos.count; v++) {
                                const uint8_t *p = tPos.ptr + v * tPos.stride;
                                prim.morphTargets[t].positionDeltas[v] = simd_make_float3(
                                    VRMReadFloatComponent(p + 0 * cs, tPos.componentType, tPos.normalized),
                                    VRMReadFloatComponent(p + 1 * cs, tPos.componentType, tPos.normalized),
                                    VRMReadFloatComponent(p + 2 * cs, tPos.componentType, tPos.normalized)
                                );
                            }
                            prim.hasMorphs = YES;
                        }
                    }
                    if (tDict[@"NORMAL"] != nil) {
                        GLTFAccessorView tNrm;
                        if (VRMResolveAccessor(gltf, [tDict[@"NORMAL"] intValue], binPtr, binLen, tNrm) &&
                            tNrm.count == posView.count) {
                            prim.morphTargets[t].normalDeltas.resize(tNrm.count);
                            size_t cs = VRMComponentSize(tNrm.componentType);
                            for (size_t v = 0; v < tNrm.count; v++) {
                                const uint8_t *p = tNrm.ptr + v * tNrm.stride;
                                prim.morphTargets[t].normalDeltas[v] = simd_make_float3(
                                    VRMReadFloatComponent(p + 0 * cs, tNrm.componentType, tNrm.normalized),
                                    VRMReadFloatComponent(p + 1 * cs, tNrm.componentType, tNrm.normalized),
                                    VRMReadFloatComponent(p + 2 * cs, tNrm.componentType, tNrm.normalized)
                                );
                            }
                            prim.hasMorphs = YES;
                        }
                    }
                }
            }

            prim.workingVertices = prim.baseVertices;
            prim.vertexBuffer = [device newBufferWithBytes:prim.workingVertices.data()
                                                    length:prim.workingVertices.size() * sizeof(VRMVertex)
                                                   options:MTLResourceStorageModeShared];
            prim.indexBuffer = [device newBufferWithBytes:prim.indices.data()
                                                   length:prim.indices.size() * sizeof(uint32_t)
                                                  options:MTLResourceStorageModeShared];

            int primIndex = (int)model->primitives.size();
            model->primitives.push_back(std::move(prim));
            model->meshToPrimitiveIndices[(int)mIdx].push_back(primIndex);
        }
    }

    // 6. Parse VRM 1.0 (VRMC_vrm) or VRM 0.x (VRM) metadata
    NSDictionary *exts = gltf[@"extensions"];
    NSDictionary *vrm1 = [exts isKindOfClass:[NSDictionary class]] ? exts[@"VRMC_vrm"] : nil;
    NSDictionary *vrm0 = [exts isKindOfClass:[NSDictionary class]] ? exts[@"VRM"] : nil;

    if ([vrm1 isKindOfClass:[NSDictionary class]]) {
        model.isVRM1 = YES;
        NSDictionary *humanBones = vrm1[@"humanoid"][@"humanBones"];
        if ([humanBones isKindOfClass:[NSDictionary class]]) {
            for (NSString *boneName in humanBones) {
                NSDictionary *bInfo = humanBones[boneName];
                if ([bInfo isKindOfClass:[NSDictionary class]] && bInfo[@"node"] != nil) {
                    model->humanoidBones[std::string(boneName.UTF8String)] = [bInfo[@"node"] intValue];
                }
            }
        }
        NSDictionary *presetExps = vrm1[@"expressions"][@"preset"];
        if ([presetExps isKindOfClass:[NSDictionary class]]) {
            for (NSString *expName in presetExps) {
                std::string key = VRMNormalizeExpressionName(expName);
                NSArray *binds = presetExps[expName][@"morphTargetBinds"];
                if ([binds isKindOfClass:[NSArray class]]) {
                    for (NSDictionary *b in binds) {
                        int nodeIdx = b[@"node"] != nil ? [b[@"node"] intValue] : -1;
                        int morphIdx = b[@"index"] != nil ? [b[@"index"] intValue] : -1;
                        float weight = b[@"weight"] != nil ? [b[@"weight"] floatValue] : 1.0f;
                        if (nodeIdx >= 0 && nodeIdx < (int)model->nodes.size() && model->nodes[nodeIdx].meshIndex >= 0 && morphIdx >= 0) {
                            model->expressions[key].push_back({model->nodes[nodeIdx].meshIndex, morphIdx, weight});
                        }
                    }
                }
            }
        }
        // VRM 1.0 SpringBone
        NSDictionary *sb1 = exts[@"VRMC_springBone"];
        if ([sb1 isKindOfClass:[NSDictionary class]]) {
            NSArray *springs = sb1[@"springs"];
            if ([springs isKindOfClass:[NSArray class]]) {
                for (NSDictionary *sp in springs) {
                    NSArray *joints = sp[@"joints"];
                    if (![joints isKindOfClass:[NSArray class]] || joints.count < 2) continue;
                    for (NSUInteger j = 0; j + 1 < joints.count; j++) {
                        NSDictionary *jd = joints[j];
                        NSDictionary *nextJd = joints[j + 1];
                        if (jd[@"node"] == nil || nextJd[@"node"] == nil) continue;
                        VRMSpringBoneItem item;
                        item.nodeIndex = [jd[@"node"] intValue];
                        item.childNodeIndex = [nextJd[@"node"] intValue];
                        item.stiffness = jd[@"stiffness"] ? [jd[@"stiffness"] floatValue] : 0.8f;
                        item.dragForce = jd[@"dragForce"] ? [jd[@"dragForce"] floatValue] : 0.45f;
                        item.gravityPower = jd[@"gravityPower"] ? [jd[@"gravityPower"] floatValue] : 0.12f;
                        if (item.nodeIndex >= 0 && item.nodeIndex < (int)model->nodes.size() &&
                            item.childNodeIndex >= 0 && item.childNodeIndex < (int)model->nodes.size()) {
                            model->springBones.push_back(item);
                        }
                    }
                }
            }
            NSArray *cols1 = sb1[@"colliders"];
            if ([cols1 isKindOfClass:[NSArray class]]) {
                for (NSDictionary *cd in cols1) {
                    int nIdx = cd[@"node"] != nil ? [cd[@"node"] intValue] : -1;
                    NSDictionary *sph = cd[@"shape"][@"sphere"];
                    if (nIdx >= 0 && nIdx < (int)model->nodes.size() && [sph isKindOfClass:[NSDictionary class]]) {
                        VRMSpringCollider col;
                        col.nodeIndex = nIdx;
                        NSArray *off = sph[@"offset"];
                        if ([off isKindOfClass:[NSArray class]] && off.count >= 3) {
                            col.offset = simd_make_float3([off[0] floatValue], [off[1] floatValue], [off[2] floatValue]);
                        }
                        col.radius = sph[@"radius"] ? [sph[@"radius"] floatValue] : 0.05f;
                        model->springColliders.push_back(col);
                    }
                }
            }
        }
    } else if ([vrm0 isKindOfClass:[NSDictionary class]]) {
        model.isVRM1 = NO;
        NSArray *humanBones = vrm0[@"humanoid"][@"humanBones"];
        if ([humanBones isKindOfClass:[NSArray class]]) {
            for (NSDictionary *bInfo in humanBones) {
                NSString *bName = bInfo[@"bone"];
                if ([bName isKindOfClass:[NSString class]] && bInfo[@"node"] != nil) {
                    model->humanoidBones[std::string(bName.UTF8String)] = [bInfo[@"node"] intValue];
                }
            }
        }
        NSArray *groups = vrm0[@"blendShapeMaster"][@"blendShapeGroups"];
        if ([groups isKindOfClass:[NSArray class]]) {
            for (NSDictionary *g in groups) {
                NSString *presetName = g[@"presetName"] ?: g[@"name"];
                if (![presetName isKindOfClass:[NSString class]]) continue;
                std::string key = VRMNormalizeExpressionName(presetName);
                NSArray *binds = g[@"binds"];
                if ([binds isKindOfClass:[NSArray class]]) {
                    for (NSDictionary *b in binds) {
                        int meshIdx = b[@"mesh"] != nil ? [b[@"mesh"] intValue] : -1;
                        int morphIdx = b[@"index"] != nil ? [b[@"index"] intValue] : -1;
                        float weight = b[@"weight"] != nil ? ([b[@"weight"] floatValue] / 100.0f) : 1.0f;
                        if (meshIdx >= 0 && morphIdx >= 0) {
                            model->expressions[key].push_back({meshIdx, morphIdx, weight});
                        }
                    }
                }
            }
        }
        // VRM 0.x secondaryAnimation
        NSArray *boneGroups = vrm0[@"secondaryAnimation"][@"boneGroups"];
        if ([boneGroups isKindOfClass:[NSArray class]]) {
            for (NSDictionary *bg in boneGroups) {
                float stiff = bg[@"stiffiness"] ? [bg[@"stiffiness"] floatValue] : 0.8f;
                float drag = bg[@"dragForce"] ? [bg[@"dragForce"] floatValue] : 0.45f;
                float grav = bg[@"gravityPower"] ? [bg[@"gravityPower"] floatValue] : 0.12f;
                NSArray *roots = bg[@"bones"];
                if (![roots isKindOfClass:[NSArray class]]) continue;
                for (NSNumber *rn in roots) {
                    // Traverse chain from each root bone
                    int cur = rn.intValue;
                    int depth = 0;
                    while (cur >= 0 && cur < (int)model->nodes.size() && !model->nodes[cur].children.empty() && depth < 10) {
                        int child = model->nodes[cur].children[0];
                        VRMSpringBoneItem item;
                        item.nodeIndex = cur;
                        item.childNodeIndex = child;
                        item.stiffness = stiff;
                        item.dragForce = drag;
                        item.gravityPower = grav;
                        model->springBones.push_back(item);
                        cur = child;
                        depth++;
                    }
                }
            }
        }
        // VRM 0.x MToon materialProperties (_ShadeColor, _Cutoff)
        NSArray *matProps = vrm0[@"materialProperties"];
        if ([matProps isKindOfClass:[NSArray class]]) {
            size_t mCnt = std::min<size_t>(matProps.count, model->materials.size());
            for (size_t mi = 0; mi < mCnt; mi++) {
                NSDictionary *mp = matProps[mi];
                NSDictionary *vecProps = mp[@"vectorProperties"];
                if ([vecProps isKindOfClass:[NSDictionary class]]) {
                    NSArray *sc = vecProps[@"_ShadeColor"];
                    if ([sc isKindOfClass:[NSArray class]] && sc.count >= 3) {
                        model->materials[mi].shadeColorFactor = simd_make_float4([sc[0] floatValue], [sc[1] floatValue], [sc[2] floatValue], 1.0f);
                    }
                }
                NSDictionary *fltProps = mp[@"floatProperties"];
                if ([fltProps isKindOfClass:[NSDictionary class]] && fltProps[@"_Cutoff"] != nil) {
                    model->materials[mi].alphaCutoff = [fltProps[@"_Cutoff"] floatValue];
                }
            }
        }
        // VRM 0.x secondaryAnimation colliderGroups
        NSArray *colGroups = vrm0[@"secondaryAnimation"][@"colliderGroups"];
        if ([colGroups isKindOfClass:[NSArray class]]) {
            for (NSDictionary *cg in colGroups) {
                int nIdx = cg[@"node"] != nil ? [cg[@"node"] intValue] : -1;
                NSArray *cols = cg[@"colliders"];
                if (nIdx < 0 || nIdx >= (int)model->nodes.size() || ![cols isKindOfClass:[NSArray class]]) continue;
                for (NSDictionary *cd in cols) {
                    VRMSpringCollider col;
                    col.nodeIndex = nIdx;
                    NSDictionary *off = cd[@"offset"];
                    if ([off isKindOfClass:[NSDictionary class]]) {
                        col.offset = simd_make_float3([off[@"x"] floatValue], [off[@"y"] floatValue], [off[@"z"] floatValue]);
                    }
                    col.radius = cd[@"radius"] ? [cd[@"radius"] floatValue] : 0.05f;
                    model->springColliders.push_back(col);
                }
            }
        }
    }

    // 7. Compute initial world matrices, head position, and springBone rest lengths
    [model resetPoseToRest];
    [model applyNaturalArmPose];
    [model updateWorldMatrices];

    for (auto &sb : model->springBones) {
        simd_float3 p0 = simd_make_float3(model->nodes[sb.nodeIndex].worldMatrix.columns[3].x,
                                          model->nodes[sb.nodeIndex].worldMatrix.columns[3].y,
                                          model->nodes[sb.nodeIndex].worldMatrix.columns[3].z);
        simd_float3 p1 = simd_make_float3(model->nodes[sb.childNodeIndex].worldMatrix.columns[3].x,
                                          model->nodes[sb.childNodeIndex].worldMatrix.columns[3].y,
                                          model->nodes[sb.childNodeIndex].worldMatrix.columns[3].z);
        float d = simd_length(p1 - p0);
        sb.boneLength = d > 0.005f ? d : 0.06f;
        simd_float3 localOff = model->nodes[sb.childNodeIndex].baseTranslation;
        sb.localBoneAxis = simd_length(localOff) > 1e-4f ? simd_normalize(localOff) : simd_make_float3(0, -1, 0);
        sb.currentTail = p1;
        sb.prevTail = p1;
        sb.initialized = YES;
    }

    float estH = (maxY > minY) ? (maxY - minY) : 1.6f;
    model.estimatedHeight = estH;

    auto headIt = model->humanoidBones.find("head");
    if (headIt != model->humanoidBones.end() && headIt->second >= 0 && headIt->second < (int)model->nodes.size()) {
        simd_float4 col3 = model->nodes[headIt->second].worldMatrix.columns[3];
        model.headRestWorldPosition = simd_make_float3(col3.x, col3.y, col3.z);
    } else {
        model.headRestWorldPosition = simd_make_float3(0.0f, minY + estH * 0.84f, 0.0f);
    }

    return model;
}

- (void)resetPoseToRest {
    for (auto &n : nodes) {
        n.translation = n.baseTranslation;
        n.rotation = n.baseRotation;
        n.scale = n.baseScale;
    }
}

- (void)applyNaturalArmPose {
    // Relax T-pose arms down (~64 degrees) so the avatar looks natural in video calls
    float sign = self.isVRM1 ? 1.0f : -1.0f;
    auto relaxArm = [&](const char *name, float angleZ, float angleY) {
        auto it = humanoidBones.find(name);
        if (it == humanoidBones.end()) return;
        int idx = it->second;
        if (idx < 0 || idx >= (int)nodes.size()) return;
        simd_quatf qz = simd_quaternion(angleZ, simd_make_float3(0, 0, 1));
        simd_quatf qy = simd_quaternion(angleY, simd_make_float3(0, 1, 0));
        nodes[idx].rotation = simd_normalize(simd_mul(nodes[idx].baseRotation, simd_mul(qz, qy)));
    };
    relaxArm("leftUpperArm", -1.10f * sign, 0.08f * sign);
    relaxArm("rightUpperArm", 1.10f * sign, -0.08f * sign);
    relaxArm("leftLowerArm", -0.15f * sign, 0.15f * sign);
    relaxArm("rightLowerArm", 0.15f * sign, -0.15f * sign);
}

- (void)updateWorldMatrices {
    for (int idx : nodeOrder) {
        VRMNode &n = nodes[idx];
        n.localMatrix = VRMMakeTRS(n.translation, n.rotation, n.scale);
        if (n.parent >= 0) {
            n.worldMatrix = simd_mul(nodes[n.parent].worldMatrix, n.localMatrix);
        } else {
            n.worldMatrix = n.localMatrix;
        }
    }
}

- (void)updateSpringBonesWithDeltaTime:(float)dt strength:(float)strength {
    if (springBones.empty() || strength <= 0.01f) return;
    float clampedDt = std::min(std::max(dt, 0.004f), 0.033f);
    float sMul = std::min(std::max(strength, 0.0f), 2.0f);

    for (auto &sb : springBones) {
        VRMNode &node = nodes[sb.nodeIndex];
        simd_float4x4 parentWorld = (node.parent >= 0) ? nodes[node.parent].worldMatrix : matrix_identity_float4x4;
        simd_float3 headPos = simd_make_float3(node.worldMatrix.columns[3].x,
                                               node.worldMatrix.columns[3].y,
                                               node.worldMatrix.columns[3].z);

        simd_float4 restWorld4 = simd_mul(parentWorld, simd_mul(VRMMakeTRS(node.baseTranslation, node.baseRotation, node.baseScale),
                                                                simd_make_float4(sb.localBoneAxis * sb.boneLength, 1.0f)));
        simd_float3 restTail = simd_make_float3(restWorld4.x, restWorld4.y, restWorld4.z);

        if (!sb.initialized) {
            sb.currentTail = restTail;
            sb.prevTail = restTail;
            sb.initialized = YES;
        }

        float drag = std::max(0.35f, std::min(sb.dragForce, 0.82f));
        float stiff = std::max(0.65f, std::min(sb.stiffness, 2.5f));
        float grav = std::max(0.18f, sb.gravityPower);
        simd_float3 vel = (sb.currentTail - sb.prevTail) * (1.0f - drag);
        simd_float3 nextTail = sb.currentTail + vel
                             + (restTail - sb.currentTail) * std::min(0.65f, stiff * clampedDt * 12.0f)
                             + sb.gravityDir * (grav * clampedDt * 0.35f);

        // Sphere collider push-out (keeps hair from clipping through head/face)
        for (const auto &col : springColliders) {
            if (col.nodeIndex < 0 || col.nodeIndex >= (int)nodes.size()) continue;
            simd_float4 cWorld4 = simd_mul(nodes[col.nodeIndex].worldMatrix, simd_make_float4(col.offset, 1.0f));
            simd_float3 cPos = simd_make_float3(cWorld4.x, cWorld4.y, cWorld4.z);
            float minDist = col.radius + sb.hitRadius;
            simd_float3 diff = nextTail - cPos;
            float dist = simd_length(diff);
            if (dist < minDist && dist > 1e-5f) {
                nextTail = cPos + (diff / dist) * minDist;
            }
        }

        simd_float3 dir = nextTail - headPos;
        float dLen = simd_length(dir);
        if (dLen > 1e-5f) {
            nextTail = headPos + (dir / dLen) * sb.boneLength;
        } else {
            nextTail = restTail;
        }

        sb.prevTail = sb.currentTail;
        sb.currentTail = nextTail;

        // Apply rotation delta from rest direction to simulated direction
        simd_float3 restDir = restTail - headPos;
        simd_float3 curDir = nextTail - headPos;
        if (simd_length(restDir) > 1e-4f && simd_length(curDir) > 1e-4f) {
            simd_float3 a = simd_normalize(restDir);
            simd_float3 b = simd_normalize(curDir);
            float dot = std::max(-1.0f, std::min(1.0f, simd_dot(a, b)));
            if (dot < 0.9999f) {
                simd_float3 axis = simd_cross(a, b);
                if (simd_length(axis) > 1e-5f) {
                    float angle = std::min(acosf(dot) * sMul, 0.36f);
                    // Convert world delta into local space approximately
                    simd_float3x3 invParentRot = simd_transpose(simd_matrix(
                        simd_normalize(simd_make_float3(parentWorld.columns[0].x, parentWorld.columns[0].y, parentWorld.columns[0].z)),
                        simd_normalize(simd_make_float3(parentWorld.columns[1].x, parentWorld.columns[1].y, parentWorld.columns[1].z)),
                        simd_normalize(simd_make_float3(parentWorld.columns[2].x, parentWorld.columns[2].y, parentWorld.columns[2].z))
                    ));
                    simd_float3 localAxis = simd_mul(invParentRot, simd_normalize(axis));
                    simd_quatf localDelta = simd_quaternion(angle, simd_normalize(localAxis));
                    node.rotation = simd_normalize(simd_mul(localDelta, node.baseRotation));
                }
            }
        }
    }
    [self updateWorldMatrices];
}

- (void)applyExpressionWeights:(const std::unordered_map<std::string, float> &)weights {
    // Accumulate morph weights per (meshIndex, morphIndex)
    std::unordered_map<int, std::unordered_map<int, float>> meshMorphWeights;
    for (const auto &kv : weights) {
        if (kv.second <= 0.001f) continue;
        auto expIt = expressions.find(kv.first);
        if (expIt == expressions.end()) continue;
        for (const auto &bind : expIt->second) {
            float &acc = meshMorphWeights[bind.meshIndex][bind.morphIndex];
            acc = std::min(1.0f, acc + kv.second * bind.weight);
        }
    }

    for (auto &prim : primitives) {
        if (!prim.hasMorphs || !prim.vertexBuffer) continue;
        // Reset working vertices to base
        memcpy(prim.workingVertices.data(), prim.baseVertices.data(), prim.baseVertices.size() * sizeof(VRMVertex));

        auto it = meshMorphWeights.find(prim.meshIndex);
        if (it != meshMorphWeights.end()) {
            for (const auto &mw : it->second) {
                int mIdx = mw.first;
                float w = mw.second;
                if (w <= 0.001f || mIdx < 0 || mIdx >= (int)prim.morphTargets.size()) continue;
                const auto &deltas = prim.morphTargets[mIdx].positionDeltas;
                if (deltas.size() != prim.workingVertices.size()) continue;
                for (size_t v = 0; v < deltas.size(); v++) {
                    prim.workingVertices[v].position += deltas[v] * w;
                }
                const auto &nDeltas = prim.morphTargets[mIdx].normalDeltas;
                if (nDeltas.size() == prim.workingVertices.size()) {
                    for (size_t v = 0; v < nDeltas.size(); v++) {
                        simd_float3 nSum = prim.workingVertices[v].normal + nDeltas[v] * w;
                        if (simd_length(nSum) > 1e-5f) {
                            prim.workingVertices[v].normal = simd_normalize(nSum);
                        }
                    }
                }
            }
        }
        memcpy(prim.vertexBuffer.contents, prim.workingVertices.data(), prim.workingVertices.size() * sizeof(VRMVertex));
    }
}

@end
