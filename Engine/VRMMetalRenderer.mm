#import "VRMMetalRenderer.h"
#import "VRMModel.h"
#import <Metal/Metal.h>
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <simd/simd.h>
#import <vector>
#import <unordered_map>
#import <cmath>
#import <os/lock.h>

static const int kMaxJoints = 256;

struct VRMFrameUniforms {
    simd_float4x4 viewProj;
    simd_float4x4 modelMatrix;
    simd_float4 lightDir;
    simd_float4 cameraPos;
    simd_float4 baseColor;
    simd_float4 shadeColor;
    float alphaCutoff;
    int useSkinning;
    int alphaMode;
    float pad;
};

struct VRMBgUniforms {
    simd_float4 solidColor;
    int mode; // 0=solid, 1=image, 2=cameraNV12
    int mirrorX;
    int rotateQuarterTurns; // 0, 1(90), 2(180), 3(270)
    int fullRange;
};

struct VRMConvUniforms {
    int width;
    int height;
    int fullRange;
    int rotateQuarterTurns;
    int mirrorX;
    int pad0;
    int pad1;
    int pad2;
};

static const char * const kVRMMetalShaderSourceC = R"(
#include <metal_stdlib>
using namespace metal;

struct VRMVertexIn {
    float3 position;
    float3 normal;
    float2 uv;
    ushort4 joints;
    float4 weights;
};

struct VRMFrameUniforms {
    float4x4 viewProj;
    float4x4 modelMatrix;
    float4 lightDir;
    float4 cameraPos;
    float4 baseColor;
    float4 shadeColor;
    float alphaCutoff;
    int useSkinning;
    int alphaMode;
    float pad;
};

struct VRMVertexOut {
    float4 position [[position]];
    float3 worldNormal;
    float3 worldPos;
    float2 uv;
};

vertex VRMVertexOut vrm_vertex_main(
    const device VRMVertexIn *verts [[buffer(0)]],
    constant VRMFrameUniforms &u [[buffer(1)]],
    const device float4x4 *jointMats [[buffer(2)]],
    uint vid [[vertex_id]])
{
    VRMVertexIn v = verts[vid];
    float4 pos = float4(v.position, 1.0);
    float3 nrm = v.normal;

    if (u.useSkinning != 0) {
        float4x4 skinMat =
            jointMats[min((uint)v.joints.x, 255u)] * v.weights.x +
            jointMats[min((uint)v.joints.y, 255u)] * v.weights.y +
            jointMats[min((uint)v.joints.z, 255u)] * v.weights.z +
            jointMats[min((uint)v.joints.w, 255u)] * v.weights.w;
        pos = skinMat * pos;
        nrm = (skinMat * float4(nrm, 0.0)).xyz;
    }

    float4 worldPos = u.modelMatrix * pos;
    float3 worldN = normalize((u.modelMatrix * float4(nrm, 0.0)).xyz + float3(1e-5));

    VRMVertexOut out;
    out.position = u.viewProj * worldPos;
    out.worldNormal = worldN;
    out.worldPos = worldPos.xyz;
    out.uv = v.uv;
    return out;
}

fragment float4 vrm_fragment_main(
    VRMVertexOut in [[stage_in]],
    constant VRMFrameUniforms &u [[buffer(1)]],
    texture2d<float> baseTex [[texture(0)]])
{
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::repeat);
    float4 texCol = baseTex.sample(s, in.uv);
    float4 albedo = texCol * u.baseColor;

    if (u.alphaMode == 1 && albedo.a < u.alphaCutoff) {
        discard_fragment();
    }

    // 3-Point 3D Studio Anime Shading (depth, form shadow, specular sheen, rim separation)
    float3 N = normalize(in.worldNormal);
    float3 L = normalize(u.lightDir.xyz);
    float3 V = normalize(u.cameraPos.xyz - in.worldPos);

    // Soft-core toon ramp + half-Lambert 3D sculptural shading
    float ndl = dot(N, L);
    float halfLambert = ndl * 0.5 + 0.5;
    float toonRamp = smoothstep(-0.18, 0.28, ndl);
    float sculpt = mix(halfLambert, toonRamp, 0.62);

    // Hemisphere ambient (slight warm top, deeper cool underside for 3D volume)
    float hemi = N.y * 0.5 + 0.5;
    float3 hemiTint = mix(float3(0.84, 0.85, 0.92), float3(1.03, 1.01, 0.99), hemi);

    // Deeper shaded tone so skin/hair/clothes have clear 3D form instead of flat white
    float3 shadeTint = min(u.shadeColor.rgb, float3(0.76, 0.72, 0.80));
    float3 baseLit = albedo.rgb * 0.96 * hemiTint;
    float3 baseShade = albedo.rgb * shadeTint * 0.82;
    float3 finalRGB = mix(baseShade, baseLit, sculpt);

    // Crisp specular sheen (gives life to hair strands and eyes)
    float3 H = normalize(L + V);
    float spec = pow(max(dot(N, H), 0.0), 26.0) * 0.13 * smoothstep(0.0, 0.35, ndl);
    finalRGB += float3(1.0, 0.98, 0.96) * spec;

    // Back-left studio rim light for 3D depth separation from background
    float3 rimL = normalize(float3(-0.65, 0.45, -0.60));
    float fresnel = pow(clamp(1.0 - max(dot(N, V), 0.0), 0.0, 1.0), 3.4);
    float rimMask = smoothstep(-0.2, 0.6, dot(N, rimL) + 0.35);
    finalRGB += float3(0.86, 0.90, 1.0) * (fresnel * rimMask * 0.24);

    // Gentle S-curve contrast polish (prevents washed-out sticker appearance)
    finalRGB = clamp(finalRGB, 0.0, 1.0);
    finalRGB = mix(finalRGB, finalRGB * finalRGB * (3.0 - 2.0 * finalRGB), 0.16);

    return float4(finalRGB, albedo.a);
}

struct BGOut {
    float4 position [[position]];
    float2 uv;
};

struct VRMBgUniforms {
    float4 solidColor;
    int mode;
    int mirrorX;
    int rotateQuarterTurns;
    int fullRange;
};

vertex BGOut bg_vertex_main(uint vid [[vertex_id]]) {
    float2 pos[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    float2 uv[4] = {
        float2(0.0, 1.0),
        float2(1.0, 1.0),
        float2(0.0, 0.0),
        float2(1.0, 0.0)
    };
    BGOut out;
    out.position = float4(pos[vid], 0.999, 1.0);
    out.uv = uv[vid];
    return out;
}

fragment float4 bg_fragment_main(
    BGOut in [[stage_in]],
    constant VRMBgUniforms &u [[buffer(0)]],
    texture2d<float> bgImage [[texture(0)]],
    texture2d<float> camY [[texture(1)]],
    texture2d<float> camUV [[texture(2)]])
{
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    if (u.mode == 0) {
        // Studio radial spotlight + vertical depth gradient
        float2 centered = in.uv - float2(0.5, 0.42);
        float vig = clamp(1.0 - dot(centered, centered) * 1.15, 0.55, 1.15);
        float grad = mix(0.82, 1.08, 1.0 - in.uv.y);
        return float4(clamp(u.solidColor.rgb * grad * vig, 0.0, 1.0), 1.0);
    } else if (u.mode == 1) {
        return bgImage.sample(s, in.uv);
    } else {
        float2 uv = in.uv;
        if (u.mirrorX != 0) uv.x = 1.0 - uv.x;
        if (u.rotateQuarterTurns == 1) uv = float2(1.0 - uv.y, uv.x);
        else if (u.rotateQuarterTurns == 2) uv = float2(1.0 - uv.x, 1.0 - uv.y);
        else if (u.rotateQuarterTurns == 3) uv = float2(uv.y, 1.0 - uv.x);
        float y = camY.sample(s, uv).r;
        float2 cbcr = camUV.sample(s, uv).rg - float2(0.5, 0.5);
        float yAdj = (u.fullRange != 0) ? y : ((y - 0.062745) * 1.164384);
        float r = yAdj + 1.402 * cbcr.y;
        float g = yAdj - 0.344136 * cbcr.x - 0.714136 * cbcr.y;
        float b = yAdj + 1.772 * cbcr.x;
        return float4(clamp(float3(r, g, b), 0.0, 1.0), 1.0);
    }
}

struct VRMConvUniforms {
    int width;
    int height;
    int fullRange;
    int rotateQuarterTurns;
    int mirrorX;
    int pad0;
    int pad1;
    int pad2;
};

static inline float2 mapOutputToSrcUV(uint2 gid, int outW, int outH, int rot, int mirrorX) {
    float u = (float(gid.x) + 0.5) / float(outW);
    float v = (float(gid.y) + 0.5) / float(outH);
    if (mirrorX != 0) u = 1.0 - u;
    if (rot == 1) return float2(v, 1.0 - u);
    if (rot == 2) return float2(1.0 - u, 1.0 - v);
    if (rot == 3) return float2(1.0 - v, u);
    return float2(u, v);
}

kernel void bgra_to_nv12_y(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    texture2d<float, access::write> outY [[texture(1)]],
    constant VRMConvUniforms &u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= outY.get_width() || gid.y >= outY.get_height()) return;
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float2 uv = mapOutputToSrcUV(gid, u.width, u.height, u.rotateQuarterTurns, u.mirrorX);
    float3 rgb = srcTex.sample(s, uv).rgb;
    float y = 0.299 * rgb.r + 0.587 * rgb.g + 0.114 * rgb.b;
    if (u.fullRange == 0) {
        y = y * (219.0 / 255.0) + (16.0 / 255.0);
    }
    outY.write(float4(clamp(y, 0.0, 1.0), 0, 0, 1), gid);
}

kernel void bgra_to_nv12_uv(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    texture2d<float, access::write> outUV [[texture(1)]],
    constant VRMConvUniforms &u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= outUV.get_width() || gid.y >= outUV.get_height()) return;
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    uint2 fullPos = uint2(gid.x * 2, gid.y * 2);
    float2 uv = mapOutputToSrcUV(fullPos, u.width, u.height, u.rotateQuarterTurns, u.mirrorX);
    float3 rgb = srcTex.sample(s, uv).rgb;
    float cb = -0.168736 * rgb.r - 0.331264 * rgb.g + 0.5 * rgb.b + 0.5;
    float cr =  0.5 * rgb.r - 0.418688 * rgb.g - 0.081312 * rgb.b + 0.5;
    if (u.fullRange == 0) {
        cb = (cb - 0.5) * (224.0 / 255.0) + 0.5;
        cr = (cr - 0.5) * (224.0 / 255.0) + 0.5;
    }
    outUV.write(float4(clamp(cb, 0.0, 1.0), clamp(cr, 0.0, 1.0), 0, 1), gid);
}
)";

static simd_float4x4 VRMPerspective(float fovYRad, float aspect, float nearZ, float farZ) {
    float ys = 1.0f / tanf(fovYRad * 0.5f);
    float xs = ys / aspect;
    float zs = farZ / (nearZ - farZ);
    simd_float4x4 m = {0};
    m.columns[0] = simd_make_float4(xs, 0, 0, 0);
    m.columns[1] = simd_make_float4(0, ys, 0, 0);
    m.columns[2] = simd_make_float4(0, 0, zs, -1);
    m.columns[3] = simd_make_float4(0, 0, zs * nearZ, 0);
    return m;
}

static simd_float4x4 VRMLookAt(simd_float3 eye, simd_float3 target, simd_float3 up) {
    simd_float3 z = simd_normalize(eye - target);
    simd_float3 x = simd_normalize(simd_cross(up, z));
    simd_float3 y = simd_cross(z, x);
    simd_float4x4 m = matrix_identity_float4x4;
    m.columns[0] = simd_make_float4(x.x, y.x, z.x, 0);
    m.columns[1] = simd_make_float4(x.y, y.y, z.y, 0);
    m.columns[2] = simd_make_float4(x.z, y.z, z.z, 0);
    m.columns[3] = simd_make_float4(-simd_dot(x, eye), -simd_dot(y, eye), -simd_dot(z, eye), 1);
    return m;
}

static simd_float4 VRMParseHexColor(NSString *hex) {
    if (![hex isKindOfClass:[NSString class]]) return simd_make_float4(0.086f, 0.098f, 0.145f, 1.0f);
    NSString *clean = [hex stringByReplacingOccurrencesOfString:@"#" withString:@""];
    if (clean.length != 6) return simd_make_float4(0.086f, 0.098f, 0.145f, 1.0f);
    unsigned int val = 0;
    [[NSScanner scannerWithString:clean] scanHexInt:&val];
    return simd_make_float4(((val >> 16) & 0xFF) / 255.0f,
                            ((val >> 8) & 0xFF) / 255.0f,
                            (val & 0xFF) / 255.0f,
                            1.0f);
}

static void VRMBuildSphereMesh(std::vector<VRMVertex> &verts, std::vector<uint32_t> &inds,
                               simd_float3 center, simd_float3 radii, int stacks, int slices) {
    uint32_t base = (uint32_t)verts.size();
    for (int i = 0; i <= stacks; i++) {
        float v = (float)i / (float)stacks;
        float phi = v * (float)M_PI;
        for (int j = 0; j <= slices; j++) {
            float u = (float)j / (float)slices;
            float theta = u * 2.0f * (float)M_PI;
            simd_float3 n = simd_make_float3(sinf(phi) * cosf(theta), cosf(phi), sinf(phi) * sinf(theta));
            VRMVertex vx;
            vx.position = center + n * radii;
            vx.normal = simd_normalize(n / radii);
            vx.uv = simd_make_float2(u, v);
            vx.joints = simd_make_ushort4(0, 0, 0, 0);
            vx.weights = simd_make_float4(1, 0, 0, 0);
            verts.push_back(vx);
        }
    }
    int ring = slices + 1;
    for (int i = 0; i < stacks; i++) {
        for (int j = 0; j < slices; j++) {
            uint32_t a = base + i * ring + j;
            uint32_t b = a + ring;
            inds.push_back(a); inds.push_back(b); inds.push_back(a + 1);
            inds.push_back(a + 1); inds.push_back(b); inds.push_back(b + 1);
        }
    }
}

@interface VRMMetalRenderer () {
    CVMetalTextureCacheRef _textureCache;
    CVPixelBufferPoolRef _nv12Pool;
    size_t _poolWidth;
    size_t _poolHeight;
    OSType _poolFormat;
    CFAbsoluteTime _lastRenderTime;
    std::vector<simd_float4x4> _jointMatrices;
    dispatch_semaphore_t _inFlightSem;
    os_unfair_lock _latestLock;
    CVPixelBufferRef _latestCompletedBuf;
    // v1.4 smooth quaternion bone crossfade & living action state
    std::vector<simd_quatf> _prevBoneRots;
    BOOL _hasPrevBoneRots;
    std::unordered_map<std::string, float> _smoothedExprs;
    float _nextBlinkIn;
    float _blinkTimer;
    os_unfair_lock _actionLock;
    NSInteger _activeAction;
    CFAbsoluteTime _actionStartTime;
}
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, strong) id<MTLCommandQueue> commandQueue;
@property (nonatomic, strong) id<MTLRenderPipelineState> opaquePipeline;
@property (nonatomic, strong) id<MTLRenderPipelineState> blendPipeline;
@property (nonatomic, strong) id<MTLRenderPipelineState> bgPipeline;
@property (nonatomic, strong) id<MTLComputePipelineState> nv12YPipeline;
@property (nonatomic, strong) id<MTLComputePipelineState> nv12UVPipeline;
@property (nonatomic, strong) id<MTLDepthStencilState> depthWriteState;
@property (nonatomic, strong) id<MTLDepthStencilState> depthReadOnlyState;
@property (nonatomic, strong) id<MTLDepthStencilState> depthDisabledState;
@property (nonatomic, strong) id<MTLTexture> renderColorTex;
@property (nonatomic, strong) id<MTLTexture> renderDepthTex;
@property (nonatomic, strong) id<MTLTexture> whiteTex;
@property (nonatomic, strong) id<MTLTexture> customBgTex;
@property (nonatomic, strong) id<MTLBuffer> jointBuffer;

// Fallback procedural 3D test head buffers
@property (nonatomic, strong) id<MTLBuffer> fallbackHeadVB;
@property (nonatomic, strong) id<MTLBuffer> fallbackHeadIB;
@property (nonatomic, assign) NSUInteger fallbackHeadIndexCount;
@property (nonatomic, strong) id<MTLBuffer> fallbackEyesVB;
@property (nonatomic, strong) id<MTLBuffer> fallbackEyesIB;
@property (nonatomic, assign) NSUInteger fallbackEyesIndexCount;

@property (nonatomic, strong, nullable) VRMModel *vrmModel;
@property (nonatomic, copy) NSString *loadedModelPath;
@property (nonatomic, copy, readwrite) NSString *loadedModelDisplayName;
@property (nonatomic, assign, readwrite) BOOL hasLoadedVRM;
@property (nonatomic, strong) NSDate *bgImageModDate;
@end

@implementation VRMMetalRenderer

- (instancetype)init {
    self = [super init];
    if (self) {
        _device = MTLCreateSystemDefaultDevice();
        _commandQueue = [_device newCommandQueue];
        _jointMatrices.resize(kMaxJoints, matrix_identity_float4x4);
        _loadedModelDisplayName = @"内置测试3D头模";
        _lastRenderTime = CFAbsoluteTimeGetCurrent();
        _inFlightSem = dispatch_semaphore_create(1);
        _latestLock = OS_UNFAIR_LOCK_INIT;
        _latestCompletedBuf = NULL;
        _hasPrevBoneRots = NO;
        _nextBlinkIn = 2.8f;
        _blinkTimer = 0.0f;
        _actionLock = OS_UNFAIR_LOCK_INIT;
        _activeAction = 0;
        _actionStartTime = 0.0;

        if (_device) {
            CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, _device, NULL, &_textureCache);
            [self setupPipelines];
            [self setupFallbackAvatar];
        }
    }
    return self;
}

- (void)dealloc {
    if (_latestCompletedBuf) CVPixelBufferRelease(_latestCompletedBuf);
    if (_nv12Pool) CVPixelBufferPoolRelease(_nv12Pool);
    if (_textureCache) CFRelease(_textureCache);
}

- (void)setupPipelines {
    NSError *err = nil;
    NSString *shaderSrc = [NSString stringWithUTF8String:kVRMMetalShaderSourceC];
    id<MTLLibrary> lib = [_device newLibraryWithSource:shaderSrc options:nil error:&err];
    if (!lib) {
        [VRMCamConfig appendDiagnosticLog:[NSString stringWithFormat:@"Metal Shader 编译失败: %@", err.localizedDescription]];
        return;
    }

    MTLRenderPipelineDescriptor *vrmDesc = [[MTLRenderPipelineDescriptor alloc] init];
    vrmDesc.vertexFunction = [lib newFunctionWithName:@"vrm_vertex_main"];
    vrmDesc.fragmentFunction = [lib newFunctionWithName:@"vrm_fragment_main"];
    vrmDesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    vrmDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    _opaquePipeline = [_device newRenderPipelineStateWithDescriptor:vrmDesc error:&err];

    vrmDesc.colorAttachments[0].blendingEnabled = YES;
    vrmDesc.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
    vrmDesc.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    vrmDesc.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
    vrmDesc.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    _blendPipeline = [_device newRenderPipelineStateWithDescriptor:vrmDesc error:&err];

    MTLRenderPipelineDescriptor *bgDesc = [[MTLRenderPipelineDescriptor alloc] init];
    bgDesc.vertexFunction = [lib newFunctionWithName:@"bg_vertex_main"];
    bgDesc.fragmentFunction = [lib newFunctionWithName:@"bg_fragment_main"];
    bgDesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    bgDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    _bgPipeline = [_device newRenderPipelineStateWithDescriptor:bgDesc error:&err];

    _nv12YPipeline = [_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"bgra_to_nv12_y"] error:&err];
    _nv12UVPipeline = [_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"bgra_to_nv12_uv"] error:&err];

    MTLDepthStencilDescriptor *dsWrite = [[MTLDepthStencilDescriptor alloc] init];
    dsWrite.depthCompareFunction = MTLCompareFunctionLessEqual;
    dsWrite.depthWriteEnabled = YES;
    _depthWriteState = [_device newDepthStencilStateWithDescriptor:dsWrite];

    MTLDepthStencilDescriptor *dsRead = [[MTLDepthStencilDescriptor alloc] init];
    dsRead.depthCompareFunction = MTLCompareFunctionLessEqual;
    dsRead.depthWriteEnabled = NO;
    _depthReadOnlyState = [_device newDepthStencilStateWithDescriptor:dsRead];

    MTLDepthStencilDescriptor *dsOff = [[MTLDepthStencilDescriptor alloc] init];
    dsOff.depthCompareFunction = MTLCompareFunctionAlways;
    dsOff.depthWriteEnabled = NO;
    _depthDisabledState = [_device newDepthStencilStateWithDescriptor:dsOff];

    _jointBuffer = [_device newBufferWithLength:kMaxJoints * sizeof(simd_float4x4) options:MTLResourceStorageModeShared];

    MTLTextureDescriptor *wDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1 height:1 mipmapped:NO];
    _whiteTex = [_device newTextureWithDescriptor:wDesc];
    uint8_t px[4] = {255, 255, 255, 255};
    [_whiteTex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:px bytesPerRow:4];
}

- (void)setupFallbackAvatar {
    std::vector<VRMVertex> headVerts;
    std::vector<uint32_t> headInds;
    // Stylized head + neck + shoulders
    VRMBuildSphereMesh(headVerts, headInds, simd_make_float3(0, 0.08f, 0), simd_make_float3(0.14f, 0.16f, 0.14f), 20, 28);
    VRMBuildSphereMesh(headVerts, headInds, simd_make_float3(0, -0.10f, 0), simd_make_float3(0.055f, 0.07f, 0.055f), 10, 16);
    VRMBuildSphereMesh(headVerts, headInds, simd_make_float3(0, -0.26f, 0), simd_make_float3(0.24f, 0.16f, 0.11f), 14, 22);

    _fallbackHeadVB = [_device newBufferWithBytes:headVerts.data() length:headVerts.size() * sizeof(VRMVertex) options:MTLResourceStorageModeShared];
    _fallbackHeadIB = [_device newBufferWithBytes:headInds.data() length:headInds.size() * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    _fallbackHeadIndexCount = headInds.size();

    std::vector<VRMVertex> eyeVerts;
    std::vector<uint32_t> eyeInds;
    VRMBuildSphereMesh(eyeVerts, eyeInds, simd_make_float3(-0.05f, 0.10f, 0.125f), simd_make_float3(0.022f, 0.026f, 0.015f), 10, 14);
    VRMBuildSphereMesh(eyeVerts, eyeInds, simd_make_float3( 0.05f, 0.10f, 0.125f), simd_make_float3(0.022f, 0.026f, 0.015f), 10, 14);
    VRMBuildSphereMesh(eyeVerts, eyeInds, simd_make_float3( 0.0f,  0.02f, 0.132f), simd_make_float3(0.030f, 0.014f, 0.012f), 8, 12);

    _fallbackEyesVB = [_device newBufferWithBytes:eyeVerts.data() length:eyeVerts.size() * sizeof(VRMVertex) options:MTLResourceStorageModeShared];
    _fallbackEyesIB = [_device newBufferWithBytes:eyeInds.data() length:eyeInds.size() * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    _fallbackEyesIndexCount = eyeInds.size();
}

- (void)reloadBackgroundImageIfNeeded {
    NSString *bgPath = [VRMCamConfig backgroundImagePath];
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:bgPath error:nil];
    NSDate *mod = attrs[NSFileModificationDate];
    if (!mod) {
        _customBgTex = nil;
        _bgImageModDate = nil;
        return;
    }
    if (_bgImageModDate && [_bgImageModDate isEqualToDate:mod] && _customBgTex) return;

    UIImage *img = [UIImage imageWithContentsOfFile:bgPath];
    if (!img || !img.CGImage) return;
    size_t w = std::min<size_t>(CGImageGetWidth(img.CGImage), 1080);
    size_t h = std::min<size_t>(CGImageGetHeight(img.CGImage), 1920);
    std::vector<uint8_t> rgba(w * h * 4, 0);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(rgba.data(), w, h, 8, w * 4, cs,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return;
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), img.CGImage);
    CGContextRelease(ctx);

    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [_device newTextureWithDescriptor:desc];
    [tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:rgba.data() bytesPerRow:w * 4];
    _customBgTex = tex;
    _bgImageModDate = mod;
}

- (void)triggerActionPreset:(NSInteger)preset {
    os_unfair_lock_lock(&_actionLock);
    _activeAction = (preset >= 0 && preset <= 4) ? preset : 0;
    _actionStartTime = CFAbsoluteTimeGetCurrent();
    os_unfair_lock_unlock(&_actionLock);
}

- (void)applyConfig:(VRMCamConfig *)config {
    if (!_device) return;
    if (config.backgroundMode == VRMCamBackgroundModeCustomImage) {
        [self reloadBackgroundImageIfNeeded];
    }

    NSString *desiredPath = [config selectedModelFullPath];
    if (desiredPath.length == 0) {
        _vrmModel = nil;
        _loadedModelPath = nil;
        _loadedModelDisplayName = @"内置测试3D头模";
        _hasLoadedVRM = NO;
        return;
    }
    if ([_loadedModelPath isEqualToString:desiredPath] && _vrmModel != nil) {
        return;
    }
    NSError *err = nil;
    VRMModel *loaded = [VRMModel loadFromFile:desiredPath device:_device error:&err];
    if (loaded) {
        _vrmModel = loaded;
        _loadedModelPath = desiredPath;
        _loadedModelDisplayName = loaded.modelName;
        _hasLoadedVRM = YES;
        _hasPrevBoneRots = NO;
        _prevBoneRots.clear();
        _smoothedExprs.clear();
        NSLog(@"[VRMCam] Loaded VRM model: %@ (primitives=%lu, vrm1=%d)",
              loaded.modelName, (unsigned long)loaded->primitives.size(), loaded.isVRM1);
    } else {
        [VRMCamConfig appendDiagnosticLog:[NSString stringWithFormat:@"加载模型失败，已降级为测试头模 (%@): %@", desiredPath.lastPathComponent, err.localizedDescription]];
        _vrmModel = nil;
        _loadedModelPath = nil;
        _loadedModelDisplayName = @"内置测试3D头模（加载失败已降级）";
        _hasLoadedVRM = NO;
    }
}

- (void)ensureRenderTargetsForWidth:(size_t)w height:(size_t)h {
    if (_renderColorTex && _renderColorTex.width == w && _renderColorTex.height == h) return;

    MTLTextureDescriptor *cDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
    cDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    cDesc.storageMode = MTLStorageModePrivate;
    _renderColorTex = [_device newTextureWithDescriptor:cDesc];

    MTLTextureDescriptor *dDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:w height:h mipmapped:NO];
    dDesc.usage = MTLTextureUsageRenderTarget;
    dDesc.storageMode = MTLStorageModePrivate;
    _renderDepthTex = [_device newTextureWithDescriptor:dDesc];
}

- (void)ensureOutputPoolForWidth:(size_t)w height:(size_t)h format:(OSType)fmt {
    if (_nv12Pool && _poolWidth == w && _poolHeight == h && _poolFormat == fmt) return;
    if (_nv12Pool) {
        CVPixelBufferPoolRelease(_nv12Pool);
        _nv12Pool = NULL;
    }
    NSDictionary *poolAttrs = @{ (id)kCVPixelBufferPoolMinimumBufferCountKey: @(4) };
    NSDictionary *pbAttrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(fmt),
        (id)kCVPixelBufferWidthKey: @(w),
        (id)kCVPixelBufferHeightKey: @(h),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES
    };
    CVPixelBufferPoolCreate(kCFAllocatorDefault, (__bridge CFDictionaryRef)poolAttrs, (__bridge CFDictionaryRef)pbAttrs, &_nv12Pool);
    _poolWidth = w;
    _poolHeight = h;
    _poolFormat = fmt;
}

- (nullable CVPixelBufferRef)renderFrameForSourceBuffer:(CVPixelBufferRef)sourceBuffer
                                              faceState:(VRMFaceState)faceState
                                                 config:(VRMCamConfig *)config {
    if (!_device || !_commandQueue || !_opaquePipeline || !sourceBuffer) return NULL;

    size_t srcW = CVPixelBufferGetWidth(sourceBuffer);
    size_t srcH = CVPixelBufferGetHeight(sourceBuffer);
    OSType srcFmt = CVPixelBufferGetPixelFormatType(sourceBuffer);
    if (srcW == 0 || srcH == 0) return NULL;

    BOOL isNV12Full = (srcFmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
    BOOL isNV12Video = (srcFmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    BOOL isNV12 = isNV12Full || isNV12Video;
    if (!isNV12 && srcFmt != kCVPixelFormatType_32BGRA) {
        return NULL;
    }

    // Single-in-flight async double-buffer gate: prevents CPU/GPU race on shared Metal buffers
    BOOL hasWarmFrame = NO;
    os_unfair_lock_lock(&_latestLock);
    hasWarmFrame = (_latestCompletedBuf != NULL &&
                    CVPixelBufferGetWidth(_latestCompletedBuf) == srcW &&
                    CVPixelBufferGetHeight(_latestCompletedBuf) == srcH &&
                    CVPixelBufferGetPixelFormatType(_latestCompletedBuf) == srcFmt);
    if (hasWarmFrame && dispatch_semaphore_wait(_inFlightSem, DISPATCH_TIME_NOW) != 0) {
        CVPixelBufferRef fastRes = CVPixelBufferRetain(_latestCompletedBuf);
        os_unfair_lock_unlock(&_latestLock);
        return fastRes;
    }
    os_unfair_lock_unlock(&_latestLock);

    if (!hasWarmFrame) {
        dispatch_semaphore_wait(_inFlightSem, DISPATCH_TIME_FOREVER);
    }

    // Determine portrait render size (render upright, then rotate into sensor buffer if landscape)
    int rotTurns = 0;
    int overrideVal = (int)lroundf(config.rotationOverride);
    if (overrideVal >= 1 && overrideVal <= 4) {
        rotTurns = overrideVal - 1;
    } else if (srcW > srcH) {
        // Front camera NV12 buffers on iOS Douyin are landscape-left (270 deg for upright)
        rotTurns = 3;
    }

    size_t renW = (rotTurns == 1 || rotTurns == 3) ? srcH : srcW;
    size_t renH = (rotTurns == 1 || rotTurns == 3) ? srcW : srcH;
    // Cap internal render resolution to 540x960 for silky 30fps on video calls
    if (renW > 540 || renH > 960) {
        float sc = std::min(540.0f / (float)renW, 960.0f / (float)renH);
        renW = std::max<size_t>(2, ((size_t)(renW * sc)) & ~1ULL);
        renH = std::max<size_t>(2, ((size_t)(renH * sc)) & ~1ULL);
    }

    [self ensureRenderTargetsForWidth:renW height:renH];
    [self ensureOutputPoolForWidth:srcW height:srcH format:srcFmt];
    if (!_nv12Pool) {
        dispatch_semaphore_signal(_inFlightSem);
        return NULL;
    }

    CVPixelBufferRef outBuf = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _nv12Pool, &outBuf) != kCVReturnSuccess || !outBuf) {
        dispatch_semaphore_signal(_inFlightSem);
        return NULL;
    }

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    float dt = (float)(now - _lastRenderTime);
    _lastRenderTime = now;
    if (dt <= 0.0f || dt > 0.1f) dt = 1.0f / 30.0f;

    // Update VRM pose, living actions, 0.45s quaternion slerp crossfade, expressions, and spring bones
    if (_vrmModel) {
        [_vrmModel resetPoseToRest];
        [_vrmModel applyNaturalArmPose];

        float tNow = (float)now;
        float yawSign = _vrmModel.isVRM1 ? 1.0f : -1.0f;

        // Read active procedural action (auto-returns smoothly to 0=Relax after ~4.2s)
        NSInteger curAction = 0;
        float actionAge = 0.0f;
        os_unfair_lock_lock(&_actionLock);
        curAction = _activeAction;
        if (curAction > 0) {
            actionAge = (float)(now - _actionStartTime);
            float dur = (curAction == 3 || curAction == 4) ? 4.5f : 4.0f;
            if (actionAge > dur) {
                _activeAction = 0;
                curAction = 0;
            }
        }
        os_unfair_lock_unlock(&_actionLock);

        // Organic alive idle breathing & multi-frequency micro weight shift
        float breath = sinf(tNow * 1.9f) * 0.022f + sinf(tNow * 0.65f) * 0.008f;
        float idleSway = sinf(tNow * 0.85f) * 0.020f;
        float armBreath = sinf(tNow * 1.9f - 0.5f) * 0.032f;

        auto applyBoneDelta = [&](const char *bone, float yaw, float pitch, float roll, BOOL onCurrent) {
            auto it = _vrmModel->humanoidBones.find(bone);
            if (it == _vrmModel->humanoidBones.end()) return;
            int idx = it->second;
            if (idx < 0 || idx >= (int)_vrmModel->nodes.size()) return;
            simd_quatf qy = simd_quaternion(yaw * yawSign, simd_make_float3(0, 1, 0));
            simd_quatf qp = simd_quaternion(pitch, simd_make_float3(1, 0, 0));
            simd_quatf qr = simd_quaternion(roll * yawSign, simd_make_float3(0, 0, 1));
            simd_quatf delta = simd_mul(qy, simd_mul(qp, qr));
            simd_quatf base = onCurrent ? _vrmModel->nodes[idx].rotation : _vrmModel->nodes[idx].baseRotation;
            _vrmModel->nodes[idx].rotation = simd_normalize(simd_mul(base, delta));
        };

        float hYaw = config.enableFaceTracking ? faceState.headYaw : sinf(tNow * 0.7f) * 0.10f;
        float hPitch = config.enableFaceTracking ? faceState.headPitch : sinf(tNow * 0.5f) * 0.04f;
        float hRoll = config.enableFaceTracking ? faceState.headRoll : idleSway;
        float leanX = config.enableFaceTracking ? (faceState.faceOffsetX * 0.14f) : 0.0f;

        // Action overlay offsets (head/chest accents + arm choreography)
        float actHeadRoll = 0.0f, actHeadPitch = 0.0f, actChestBounce = 0.0f;
        float actHappyBoost = 0.0f, actRelaxedBoost = 0.0f, actSurprisedBoost = 0.0f;

        if (curAction == 1) {
            // Wave (挥手打招呼)
            float wave = sinf(actionAge * 7.5f) * 0.34f;
            actHeadRoll = 0.14f;
            actHappyBoost = 0.78f;
            applyBoneDelta("rightShoulder", 0.0f, 0.0f, 0.18f, NO);
            applyBoneDelta("rightUpperArm", 0.25f, -0.35f, -0.35f, NO);
            applyBoneDelta("rightLowerArm", 0.35f, 0.0f, -1.35f + wave, NO);
            applyBoneDelta("rightHand", 0.0f, 0.0f, wave * 0.45f, NO);
        } else if (curAction == 2) {
            // Cheer / Clapping (开心鼓掌)
            float clap = 0.5f + 0.5f * sinf(actionAge * 9.5f);
            actChestBounce = clap * 0.045f;
            actHappyBoost = 0.88f;
            applyBoneDelta("leftUpperArm",  -0.65f, -0.35f, -0.78f, NO);
            applyBoneDelta("rightUpperArm",  0.65f, -0.35f,  0.78f, NO);
            applyBoneDelta("leftLowerArm",  -0.85f + clap * 0.28f, 0.0f,  0.45f, NO);
            applyBoneDelta("rightLowerArm",  0.85f - clap * 0.28f, 0.0f, -0.45f, NO);
        } else if (curAction == 3) {
            // Thinking (托腮思考)
            actHeadRoll = -0.16f;
            actHeadPitch = -0.08f;
            actSurprisedBoost = 0.22f;
            applyBoneDelta("rightUpperArm", 0.55f, -0.55f,  0.55f, NO);
            applyBoneDelta("rightLowerArm", 0.65f, -0.25f, -1.65f, NO);
            applyBoneDelta("leftUpperArm", -0.20f, -0.15f, -0.95f, NO);
            applyBoneDelta("leftLowerArm", -0.55f,  0.0f,   0.35f, NO);
        } else if (curAction == 4) {
            // Shy / Blush (害羞歪头)
            float shySway = sinf(actionAge * 3.0f) * 0.06f;
            actHeadRoll = 0.22f + shySway;
            actHeadPitch = 0.10f;
            actRelaxedBoost = 0.72f;
            actHappyBoost = 0.35f;
            applyBoneDelta("leftShoulder",  0.0f, 0.0f, -0.14f, NO);
            applyBoneDelta("rightShoulder", 0.0f, 0.0f,  0.14f, NO);
            applyBoneDelta("leftUpperArm",  -0.42f, -0.22f, -0.88f, NO);
            applyBoneDelta("rightUpperArm",  0.42f, -0.22f,  0.88f, NO);
            applyBoneDelta("leftLowerArm",  -0.75f,  0.0f,   0.55f, NO);
            applyBoneDelta("rightLowerArm",  0.75f,  0.0f,  -0.55f, NO);
        } else {
            // Relax (自然待机)
            applyBoneDelta("leftShoulder",  0.0f, 0.0f, -breath * 0.9f - hRoll * 0.12f, NO);
            applyBoneDelta("rightShoulder", 0.0f, 0.0f,  breath * 0.9f - hRoll * 0.12f, NO);
            applyBoneDelta("leftUpperArm",  0.0f, 0.0f, -armBreath, YES);
            applyBoneDelta("rightUpperArm", 0.0f, 0.0f,  armBreath, YES);
        }

        // Full upper-body kinematic cascade (layered seamlessly with live face tracking)
        applyBoneDelta("spine",       hYaw * 0.16f, hPitch * 0.12f + breath * 0.4f, hRoll * 0.14f - leanX * 0.45f + idleSway, NO);
        applyBoneDelta("chest",       hYaw * 0.18f, hPitch * 0.14f + breath + actChestBounce, hRoll * 0.16f - leanX * 0.35f, NO);
        applyBoneDelta("upperChest",  hYaw * 0.12f, hPitch * 0.10f + breath * 0.5f, hRoll * 0.10f, NO);
        applyBoneDelta("neck",        hYaw * 0.30f, hPitch * 0.35f + actHeadPitch * 0.35f, hRoll * 0.28f + actHeadRoll * 0.35f, NO);
        applyBoneDelta("head",        hYaw * 0.58f, hPitch * 0.65f + actHeadPitch * 0.65f, hRoll * 0.55f + actHeadRoll * 0.65f, NO);
        float eyeYaw = hYaw * 0.14f + sinf(tNow * 1.3f) * 0.025f;
        float eyePitch = hPitch * 0.10f + ((curAction == 3) ? -0.10f : 0.0f);
        applyBoneDelta("leftEye",  eyeYaw, eyePitch, 0.0f, NO);
        applyBoneDelta("rightEye", eyeYaw, eyePitch, 0.0f, NO);

        // 0.45s crossFadeTo-style quaternion slerp across all humanoid bones (zero popping / snapping)
        size_t nodeCount = _vrmModel->nodes.size();
        if (!_hasPrevBoneRots || _prevBoneRots.size() != nodeCount) {
            _prevBoneRots.resize(nodeCount);
            for (size_t i = 0; i < nodeCount; i++) {
                _prevBoneRots[i] = _vrmModel->nodes[i].rotation;
            }
            _hasPrevBoneRots = YES;
        } else {
            float bodyAlpha = 1.0f - expf(-dt * 7.5f);  // ~0.45s smooth crossfade (matches voiceforge-pro)
            float headAlpha = 1.0f - expf(-dt * 15.0f); // silky yet responsive head/eye follow
            for (const auto &kv : _vrmModel->humanoidBones) {
                int idx = kv.second;
                if (idx < 0 || idx >= (int)nodeCount) continue;
                BOOL isHeadGroup = (kv.first == "head" || kv.first == "neck" || kv.first == "leftEye" || kv.first == "rightEye");
                float a = isHeadGroup ? headAlpha : bodyAlpha;
                simd_quatf prevQ = _prevBoneRots[idx];
                simd_quatf targetQ = _vrmModel->nodes[idx].rotation;
                // Ensure shortest-path slerp (avoid 360-degree flip when dot < 0)
                if (simd_dot(prevQ.vector, targetQ.vector) < 0.0f) {
                    targetQ = simd_quaternion(-targetQ.vector);
                }
                simd_quatf blended = simd_normalize(simd_slerp(prevQ, targetQ, a));
                _vrmModel->nodes[idx].rotation = blended;
                _prevBoneRots[idx] = blended;
            }
        }

        // VoiceForge-Pro style randomized natural blink (2.6~6.0s random interval, 0.18s half-sine)
        _nextBlinkIn -= dt;
        if (_nextBlinkIn <= 0.0f) {
            _blinkTimer = 0.18f;
            float r01 = (float)(arc4random_uniform(1000)) / 1000.0f;
            _nextBlinkIn = 2.6f + r01 * 3.4f;
        }
        float autoBlink = 0.0f;
        if (_blinkTimer > 0.0f) {
            _blinkTimer = std::max(0.0f, _blinkTimer - dt);
            autoBlink = sinf((_blinkTimer / 0.18f) * (float)M_PI);
        }

        // Build target expression map and apply VoiceForge-Pro exponential smoothing
        std::unordered_map<std::string, float> targetExpr;
        if (config.enableFaceTracking) {
            float bL = std::max(faceState.blinkLeft, autoBlink);
            float bR = std::max(faceState.blinkRight, autoBlink);
            if (_vrmModel->expressions.count("blinkLeft") && _vrmModel->expressions.count("blinkRight")) {
                targetExpr["blinkLeft"] = bL;
                targetExpr["blinkRight"] = bR;
            } else {
                targetExpr["blink"] = 0.5f * (bL + bR);
            }
            targetExpr["aa"] = faceState.mouthOpen * (1.0f - 0.45f * faceState.mouthRound);
            targetExpr["ou"] = faceState.mouthRound * 0.85f;
            targetExpr["happy"] = std::max(faceState.mouthSmile * 0.72f, actHappyBoost);
            targetExpr["ee"] = faceState.mouthSmile * 0.35f;
            targetExpr["relaxed"] = actRelaxedBoost;
            float surp = (faceState.browRaise > 0.22f) ? (faceState.browRaise - 0.22f) * 0.55f : 0.0f;
            targetExpr["surprised"] = std::max(surp, actSurprisedBoost);
        } else {
            if (_vrmModel->expressions.count("blinkLeft") && _vrmModel->expressions.count("blinkRight")) {
                targetExpr["blinkLeft"] = autoBlink;
                targetExpr["blinkRight"] = autoBlink;
            } else {
                targetExpr["blink"] = autoBlink;
            }
            targetExpr["happy"] = actHappyBoost;
            targetExpr["relaxed"] = actRelaxedBoost;
            targetExpr["surprised"] = actSurprisedBoost;
        }
        if (config.manualExpression == VRMCamManualExpressionHappy) targetExpr["happy"] = 1.0f;
        else if (config.manualExpression == VRMCamManualExpressionSurprised) targetExpr["surprised"] = 1.0f;
        else if (config.manualExpression == VRMCamManualExpressionBlink) {
            targetExpr["blink"] = 1.0f; targetExpr["blinkLeft"] = 1.0f; targetExpr["blinkRight"] = 1.0f;
        } else if (config.manualExpression == VRMCamManualExpressionMouthOpen) {
            targetExpr["aa"] = 0.9f;
        }

        // Smooth all active expression channels exponentially (dt*18 for blink/mouth, dt*7 for emotions)
        static const char *kTrackedExprs[] = { "blink", "blinkLeft", "blinkRight", "aa", "ou", "ee", "happy", "relaxed", "surprised" };
        for (const char *ename : kTrackedExprs) {
            std::string key(ename);
            float tVal = 0.0f;
            auto it = targetExpr.find(key);
            if (it != targetExpr.end()) tVal = it->second;
            BOOL isFast = (key == "blink" || key == "blinkLeft" || key == "blinkRight" || key == "aa" || key == "ou" || key == "ee");
            float eAlpha = 1.0f - expf(-dt * (isFast ? 18.0f : 7.0f));
            float curVal = _smoothedExprs[key];
            curVal += (tVal - curVal) * eAlpha;
            if (curVal < 0.001f) curVal = 0.0f;
            _smoothedExprs[key] = curVal;
        }
        [_vrmModel applyExpressionWeights:_smoothedExprs];

        [_vrmModel updateWorldMatrices];
        if (config.enableSpringBone) {
            [_vrmModel updateSpringBonesWithDeltaTime:dt strength:config.springBoneStrength];
        }
    }

    // Optional camera textures for passthrough background
    CVMetalTextureRef camYRef = NULL, camUVRef = NULL;
    id<MTLTexture> camYTex = _whiteTex, camUVTex = _whiteTex;
    if (config.backgroundMode == VRMCamBackgroundModeCameraPassthrough && isNV12 && _textureCache) {
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _textureCache, sourceBuffer, NULL,
                                                  MTLPixelFormatR8Unorm, srcW, srcH, 0, &camYRef);
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _textureCache, sourceBuffer, NULL,
                                                  MTLPixelFormatRG8Unorm, (srcW + 1) / 2, (srcH + 1) / 2, 1, &camUVRef);
        if (camYRef) camYTex = CVMetalTextureGetTexture(camYRef);
        if (camUVRef) camUVTex = CVMetalTextureGetTexture(camUVRef);
    }

    id<MTLCommandBuffer> cmd = [_commandQueue commandBuffer];

    MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
    rpd.colorAttachments[0].texture = _renderColorTex;
    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
    rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.08, 0.09, 0.14, 1.0);
    rpd.depthAttachment.texture = _renderDepthTex;
    rpd.depthAttachment.loadAction = MTLLoadActionClear;
    rpd.depthAttachment.storeAction = MTLStoreActionDontCare;
    rpd.depthAttachment.clearDepth = 1.0;

    id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rpd];

    // 1. Background pass
    [enc setRenderPipelineState:_bgPipeline];
    [enc setDepthStencilState:_depthDisabledState];
    VRMBgUniforms bgu;
    bgu.solidColor = VRMParseHexColor(config.backgroundColorHex);
    bgu.mode = (int)config.backgroundMode;
    if (bgu.mode == VRMCamBackgroundModeCustomImage && !_customBgTex) bgu.mode = VRMCamBackgroundModeSolid;
    if (bgu.mode == VRMCamBackgroundModeCameraPassthrough && !isNV12) bgu.mode = VRMCamBackgroundModeSolid;
    bgu.mirrorX = config.mirrorHorizontal ? 1 : 0;
    bgu.rotateQuarterTurns = rotTurns;
    bgu.fullRange = isNV12Full ? 1 : 0;
    [enc setFragmentBytes:&bgu length:sizeof(bgu) atIndex:0];
    [enc setFragmentTexture:(_customBgTex ?: _whiteTex) atIndex:0];
    [enc setFragmentTexture:camYTex atIndex:1];
    [enc setFragmentTexture:camUVTex atIndex:2];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];

    // 2. 3D Avatar pass
    float aspect = (float)renW / (float)renH;
    simd_float4x4 proj = VRMPerspective(38.0f * (float)M_PI / 180.0f, aspect, 0.05f, 30.0f);

    float scaleFactor = std::max(0.4f, std::min(2.2f, config.modelScale));
    float dist = std::max(0.45f, std::min(3.5f, config.cameraDistance / scaleFactor));
    float xOff = config.cameraOffsetX;
    float yOff = config.cameraHeightOffset;
    float yawRad = config.modelYawOffset * (float)M_PI / 180.0f;

    if (_vrmModel) {
        simd_float3 headRaw = _vrmModel.headRestWorldPosition;
        // VRM 0.x faces -Z, VRM 1.0 faces +Z; flip model 180 deg for VRM 0.x so camera always sits at +Z
        float baseFaceFlip = _vrmModel.isVRM1 ? 0.0f : (float)M_PI;
        simd_float4x4 rootRot = simd_matrix4x4(simd_quaternion(baseFaceFlip + yawRad, simd_make_float3(0, 1, 0)));
        simd_float4 headRot4 = simd_mul(rootRot, simd_make_float4(headRaw, 1.0f));
        simd_float3 head = simd_make_float3(headRot4.x, headRot4.y, headRot4.z);
        simd_float3 target = simd_make_float3(head.x + xOff, head.y - 0.08f + yOff, head.z);
        simd_float3 eye = simd_make_float3(head.x + xOff, head.y - 0.04f + yOff, head.z + dist * 0.72f);
        simd_float4x4 view = VRMLookAt(eye, target, simd_make_float3(0, 1, 0));
        simd_float4x4 viewProj = simd_mul(proj, view);

        // Pre-upload all skin palettes into dedicated slices so multi-skin VRM draws never overwrite each other
        size_t skinCount = std::max<size_t>(1, _vrmModel->skins.size());
        size_t neededJointBytes = skinCount * (size_t)kMaxJoints * sizeof(simd_float4x4);
        if (!_jointBuffer || _jointBuffer.length < neededJointBytes) {
            _jointBuffer = [_device newBufferWithLength:neededJointBytes options:MTLResourceStorageModeShared];
        }
        uint8_t *jointBase = (uint8_t *)_jointBuffer.contents;
        for (size_t sIdx = 0; sIdx < _vrmModel->skins.size(); sIdx++) {
            const VRMSkin &skin = _vrmModel->skins[sIdx];
            std::fill(_jointMatrices.begin(), _jointMatrices.end(), matrix_identity_float4x4);
            size_t jCnt = std::min<size_t>(skin.joints.size(), kMaxJoints);
            for (size_t j = 0; j < jCnt; j++) {
                int jNode = skin.joints[j];
                if (jNode >= 0 && jNode < (int)_vrmModel->nodes.size()) {
                    _jointMatrices[j] = simd_mul(_vrmModel->nodes[jNode].worldMatrix, skin.inverseBindMatrices[j]);
                }
            }
            memcpy(jointBase + sIdx * (size_t)kMaxJoints * sizeof(simd_float4x4),
                   _jointMatrices.data(),
                   (size_t)kMaxJoints * sizeof(simd_float4x4));
        }

        struct DrawItem {
            int primIndex;
            simd_float4x4 modelMat;
            BOOL useSkin;
            NSUInteger skinOffset;
            float viewDepth;
        };
        std::vector<DrawItem> opaqueItems;
        std::vector<DrawItem> blendItems;

        for (size_t nIdx = 0; nIdx < _vrmModel->nodes.size(); nIdx++) {
            const VRMNode &node = _vrmModel->nodes[nIdx];
            if (node.meshIndex < 0) continue;
            auto pIt = _vrmModel->meshToPrimitiveIndices.find(node.meshIndex);
            if (pIt == _vrmModel->meshToPrimitiveIndices.end()) continue;

            BOOL useSkin = (node.skinIndex >= 0 && node.skinIndex < (int)_vrmModel->skins.size());
            NSUInteger skinOffset = useSkin ? ((NSUInteger)node.skinIndex * (NSUInteger)kMaxJoints * sizeof(simd_float4x4)) : 0;
            simd_float4x4 modelMat = useSkin ? rootRot : simd_mul(rootRot, node.worldMatrix);

            for (int pIdx : pIt->second) {
                const VRMPrimitive &prim = _vrmModel->primitives[pIdx];
                if (!prim.vertexBuffer || !prim.indexBuffer || prim.indices.empty()) continue;
                int aMode = 0;
                if (prim.materialIndex >= 0 && prim.materialIndex < (int)_vrmModel->materials.size()) {
                    aMode = _vrmModel->materials[prim.materialIndex].alphaMode;
                }
                simd_float4 wCenter = simd_mul(modelMat, simd_make_float4(prim.localCenter, 1.0f));
                simd_float4 vCenter = simd_mul(view, wCenter);
                DrawItem item = { pIdx, modelMat, useSkin, skinOffset, vCenter.z };
                if (aMode == 2) blendItems.push_back(item);
                else opaqueItems.push_back(item);
            }
        }
        // Sort transparent items back-to-front (more negative view Z is farther from camera)
        std::sort(blendItems.begin(), blendItems.end(), [](const DrawItem &a, const DrawItem &b) {
            return a.viewDepth < b.viewDepth;
        });

        for (int pass = 0; pass < 2; pass++) {
            BOOL isBlendPass = (pass == 1);
            const auto &list = isBlendPass ? blendItems : opaqueItems;
            [enc setRenderPipelineState:(isBlendPass ? _blendPipeline : _opaquePipeline)];
            [enc setDepthStencilState:(isBlendPass ? _depthReadOnlyState : _depthWriteState)];

            for (const auto &item : list) {
                const VRMPrimitive &prim = _vrmModel->primitives[item.primIndex];
                VRMMaterial mat;
                if (prim.materialIndex >= 0 && prim.materialIndex < (int)_vrmModel->materials.size()) {
                    mat = _vrmModel->materials[prim.materialIndex];
                }
                [enc setCullMode:(mat.doubleSided ? MTLCullModeNone : MTLCullModeBack)];

                VRMFrameUniforms fu;
                fu.viewProj = viewProj;
                fu.modelMatrix = item.modelMat;
                fu.lightDir = simd_make_float4(0.58f, 0.62f, 0.52f, 0.0f);
                fu.cameraPos = simd_make_float4(eye.x, eye.y, eye.z, 1.0f);
                fu.baseColor = mat.baseColorFactor;
                fu.shadeColor = mat.shadeColorFactor;
                fu.alphaCutoff = mat.alphaCutoff;
                fu.useSkinning = item.useSkin ? 1 : 0;
                fu.alphaMode = mat.alphaMode;
                fu.pad = 0;

                id<MTLTexture> tex = _whiteTex;
                if (mat.baseColorTextureIndex >= 0 && mat.baseColorTextureIndex < (int)_vrmModel.textures.count) {
                    tex = _vrmModel.textures[mat.baseColorTextureIndex];
                }

                [enc setVertexBuffer:prim.vertexBuffer offset:0 atIndex:0];
                [enc setVertexBytes:&fu length:sizeof(fu) atIndex:1];
                [enc setVertexBuffer:_jointBuffer offset:item.skinOffset atIndex:2];
                [enc setFragmentBytes:&fu length:sizeof(fu) atIndex:1];
                [enc setFragmentTexture:tex atIndex:0];

                [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                                indexCount:prim.indices.size()
                                 indexType:MTLIndexTypeUInt32
                               indexBuffer:prim.indexBuffer
                         indexBufferOffset:0];
            }
        }
    } else if (_fallbackHeadVB && _fallbackHeadIB) {
        // Fallback procedural 3D test head (works immediately even before importing a .vrm)
        simd_float3 eye = simd_make_float3(0.0f, 0.05f + yOff, dist * 0.75f);
        simd_float4x4 view = VRMLookAt(eye, simd_make_float3(0.0f, 0.02f + yOff, 0.0f), simd_make_float3(0, 1, 0));
        simd_float4x4 viewProj = simd_mul(proj, view);
        float yaw = config.enableFaceTracking ? faceState.headYaw : sinf((float)now * 1.2f) * 0.25f;
        float pitch = config.enableFaceTracking ? faceState.headPitch : 0.0f;
        float roll = config.enableFaceTracking ? faceState.headRoll : 0.0f;
        simd_quatf q = simd_mul(simd_quaternion(yaw + yawRad, simd_make_float3(0, 1, 0)),
                                simd_mul(simd_quaternion(pitch, simd_make_float3(1, 0, 0)),
                                         simd_quaternion(roll, simd_make_float3(0, 0, 1))));
        simd_float4x4 modelMat = simd_matrix4x4(q);

        [enc setRenderPipelineState:_opaquePipeline];
        [enc setDepthStencilState:_depthWriteState];
        [enc setCullMode:MTLCullModeNone];

        VRMFrameUniforms fu;
        fu.viewProj = viewProj;
        fu.modelMatrix = modelMat;
        fu.lightDir = simd_make_float4(0.4f, 0.8f, 0.8f, 0.0f);
        fu.cameraPos = simd_make_float4(eye.x, eye.y, eye.z, 1.0f);
        fu.baseColor = simd_make_float4(0.95f, 0.85f, 0.82f, 1.0f);
        fu.shadeColor = simd_make_float4(0.80f, 0.68f, 0.72f, 1.0f);
        fu.alphaCutoff = 0.5f;
        fu.useSkinning = 0;
        fu.alphaMode = 0;
        fu.pad = 0;

        [enc setVertexBuffer:_fallbackHeadVB offset:0 atIndex:0];
        [enc setVertexBytes:&fu length:sizeof(fu) atIndex:1];
        [enc setVertexBuffer:_jointBuffer offset:0 atIndex:2];
        [enc setFragmentBytes:&fu length:sizeof(fu) atIndex:1];
        [enc setFragmentTexture:_whiteTex atIndex:0];
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:_fallbackHeadIndexCount indexType:MTLIndexTypeUInt32 indexBuffer:_fallbackHeadIB indexBufferOffset:0];

        fu.baseColor = simd_make_float4(0.18f, 0.24f, 0.38f, 1.0f);
        fu.shadeColor = simd_make_float4(0.10f, 0.14f, 0.25f, 1.0f);
        [enc setVertexBuffer:_fallbackEyesVB offset:0 atIndex:0];
        [enc setVertexBytes:&fu length:sizeof(fu) atIndex:1];
        [enc setFragmentBytes:&fu length:sizeof(fu) atIndex:1];
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:_fallbackEyesIndexCount indexType:MTLIndexTypeUInt32 indexBuffer:_fallbackEyesIB indexBufferOffset:0];
    }

    [enc endEncoding];

    // 3. Convert BGRA render target -> output CVPixelBuffer (NV12 or BGRA)
    CVMetalTextureRef outYRef = NULL, outUVRef = NULL, outBGRARef = NULL;
    if (isNV12 && _nv12YPipeline && _nv12UVPipeline && _textureCache) {
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _textureCache, outBuf, NULL,
                                                  MTLPixelFormatR8Unorm, srcW, srcH, 0, &outYRef);
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _textureCache, outBuf, NULL,
                                                  MTLPixelFormatRG8Unorm, (srcW + 1) / 2, (srcH + 1) / 2, 1, &outUVRef);
        if (outYRef && outUVRef) {
            VRMConvUniforms cu = { (int)srcW, (int)srcH, isNV12Full ? 1 : 0, rotTurns, config.mirrorHorizontal ? 1 : 0, 0, 0, 0 };
            id<MTLComputeCommandEncoder> cenc = [cmd computeCommandEncoder];

            [cenc setComputePipelineState:_nv12YPipeline];
            [cenc setTexture:_renderColorTex atIndex:0];
            [cenc setTexture:CVMetalTextureGetTexture(outYRef) atIndex:1];
            [cenc setBytes:&cu length:sizeof(cu) atIndex:0];
            MTLSize tg = MTLSizeMake(16, 16, 1);
            MTLSize gridY = MTLSizeMake((srcW + 15) / 16, (srcH + 15) / 16, 1);
            [cenc dispatchThreadgroups:gridY threadsPerThreadgroup:tg];

            [cenc setComputePipelineState:_nv12UVPipeline];
            [cenc setTexture:_renderColorTex atIndex:0];
            [cenc setTexture:CVMetalTextureGetTexture(outUVRef) atIndex:1];
            [cenc setBytes:&cu length:sizeof(cu) atIndex:0];
            MTLSize gridUV = MTLSizeMake(((srcW + 1) / 2 + 15) / 16, ((srcH + 1) / 2 + 15) / 16, 1);
            [cenc dispatchThreadgroups:gridUV threadsPerThreadgroup:tg];

            [cenc endEncoding];
        }
    } else if (srcFmt == kCVPixelFormatType_32BGRA && _textureCache) {
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _textureCache, outBuf, NULL,
                                                  MTLPixelFormatBGRA8Unorm, srcW, srcH, 0, &outBGRARef);
        if (outBGRARef) {
            id<MTLTexture> dstTex = CVMetalTextureGetTexture(outBGRARef);
            size_t copyW = std::min<size_t>(_renderColorTex.width, dstTex.width);
            size_t copyH = std::min<size_t>(_renderColorTex.height, dstTex.height);
            id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
            [blit copyFromTexture:_renderColorTex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(copyW, copyH, 1)
                        toTexture:dstTex destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
        }
    }

    if (isNV12) {
        CVBufferSetAttachment(outBuf, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(outBuf, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(outBuf, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    }

    // Async double-buffered submission: don't stall Douyin's camera thread once warmed up
    if (hasWarmFrame) {
        CVPixelBufferRetain(outBuf);
        __weak VRMMetalRenderer *weakSelf = self;
        dispatch_semaphore_t sem = _inFlightSem;
        [cmd addCompletedHandler:^(__unused id<MTLCommandBuffer> cb) {
            if (camYRef) CFRelease(camYRef);
            if (camUVRef) CFRelease(camUVRef);
            if (outYRef) CFRelease(outYRef);
            if (outUVRef) CFRelease(outUVRef);
            if (outBGRARef) CFRelease(outBGRARef);
            __strong VRMMetalRenderer *strongSelf = weakSelf;
            if (strongSelf) {
                os_unfair_lock_lock(&strongSelf->_latestLock);
                if (strongSelf->_latestCompletedBuf) CVPixelBufferRelease(strongSelf->_latestCompletedBuf);
                strongSelf->_latestCompletedBuf = outBuf; // transfers retained ownership
                os_unfair_lock_unlock(&strongSelf->_latestLock);
            } else {
                CVPixelBufferRelease(outBuf);
            }
            dispatch_semaphore_signal(sem);
        }];
        [cmd commit];
        CVPixelBufferRelease(outBuf);

        CVPixelBufferRef result = NULL;
        os_unfair_lock_lock(&_latestLock);
        if (_latestCompletedBuf) result = CVPixelBufferRetain(_latestCompletedBuf);
        os_unfair_lock_unlock(&_latestLock);
        return result;
    } else {
        // First warm-up frame (or resolution change): complete synchronously once
        [cmd commit];
        [cmd waitUntilCompleted];
        if (camYRef) CFRelease(camYRef);
        if (camUVRef) CFRelease(camUVRef);
        if (outYRef) CFRelease(outYRef);
        if (outUVRef) CFRelease(outUVRef);
        if (outBGRARef) CFRelease(outBGRARef);

        os_unfair_lock_lock(&_latestLock);
        if (_latestCompletedBuf) CVPixelBufferRelease(_latestCompletedBuf);
        _latestCompletedBuf = CVPixelBufferRetain(outBuf);
        os_unfair_lock_unlock(&_latestLock);
        dispatch_semaphore_signal(_inFlightSem);
        return outBuf;
    }
}

@end
