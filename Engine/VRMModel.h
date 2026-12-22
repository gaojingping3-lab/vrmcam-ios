#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <simd/simd.h>
#import <vector>
#import <string>
#import <unordered_map>

NS_ASSUME_NONNULL_BEGIN

struct VRMVertex {
    simd_float3 position;
    simd_float3 normal;
    simd_float2 uv;
    simd_ushort4 joints;
    simd_float4 weights;
};

struct VRMSparseDelta {
    uint32_t vertexIndex;
    simd_float3 posDelta;
};

struct VRMMorphTarget {
    std::vector<VRMSparseDelta> sparsePositions;
};

struct VRMPrimitive {
    std::vector<VRMVertex> baseVertices;
    std::vector<uint32_t> indices;
    std::vector<VRMMorphTarget> morphTargets;
    std::vector<uint32_t> morphAffectedVertices;
    std::vector<float> lastMorphWeights;
    simd_float3 localCenter = simd_make_float3(0, 0, 0);
    int materialIndex = -1;
    int meshIndex = -1;
    id<MTLBuffer> vertexBuffer = nil;
    id<MTLBuffer> indexBuffer = nil;
    BOOL hasMorphs = NO;
};

struct VRMMaterial {
    simd_float4 baseColorFactor = simd_make_float4(1, 1, 1, 1);
    simd_float4 shadeColorFactor = simd_make_float4(0.82f, 0.78f, 0.85f, 1.0f);
    int baseColorTextureIndex = -1;
    int alphaMode = 0; // 0=OPAQUE, 1=MASK, 2=BLEND
    float alphaCutoff = 0.5f;
    BOOL doubleSided = YES;
};

struct VRMNode {
    std::string name;
    int parent = -1;
    std::vector<int> children;
    simd_float3 baseTranslation = simd_make_float3(0, 0, 0);
    simd_quatf baseRotation = simd_quaternion(0.0f, 0.0f, 0.0f, 1.0f);
    simd_float3 baseScale = simd_make_float3(1, 1, 1);

    simd_float3 translation = simd_make_float3(0, 0, 0);
    simd_quatf rotation = simd_quaternion(0.0f, 0.0f, 0.0f, 1.0f);
    simd_float3 scale = simd_make_float3(1, 1, 1);

    simd_float4x4 localMatrix = matrix_identity_float4x4;
    simd_float4x4 worldMatrix = matrix_identity_float4x4;

    int meshIndex = -1;
    int skinIndex = -1;
};

struct VRMSkin {
    std::vector<int> joints;
    std::vector<simd_float4x4> inverseBindMatrices;
};

struct VRMExpressionBind {
    int meshIndex;
    int morphIndex;
    float weight;
};

struct VRMSpringCollider {
    int nodeIndex = -1;
    simd_float3 offset = simd_make_float3(0, 0, 0);
    float radius = 0.05f;
};

struct VRMSpringBoneItem {
    int nodeIndex = -1;
    int childNodeIndex = -1;
    float boneLength = 0.07f;
    float hitRadius = 0.02f;
    float stiffness = 0.8f;
    float dragForce = 0.45f;
    float gravityPower = 0.15f;
    simd_float3 gravityDir = simd_make_float3(0, -1, 0);
    simd_float3 localBoneAxis = simd_make_float3(0, -1, 0);
    simd_float3 currentTail = simd_make_float3(0, 0, 0);
    simd_float3 prevTail = simd_make_float3(0, 0, 0);
    BOOL initialized = NO;
};

@interface VRMModel : NSObject {
@public
    std::vector<VRMNode> nodes;
    std::vector<VRMSkin> skins;
    std::vector<VRMPrimitive> primitives;
    std::vector<VRMMaterial> materials;
    std::vector<VRMSpringBoneItem> springBones;
    std::vector<VRMSpringCollider> springColliders;
    std::unordered_map<std::string, int> humanoidBones;
    std::unordered_map<std::string, std::vector<VRMExpressionBind>> expressions;
    std::unordered_map<int, std::vector<int>> meshToPrimitiveIndices;
    std::vector<int> nodeOrder;
}

@property (nonatomic, strong, readonly) NSArray<id<MTLTexture>> *textures;
@property (nonatomic, copy, readonly) NSString *modelName;
@property (nonatomic, assign, readonly) BOOL isVRM1;
@property (nonatomic, assign, readonly) simd_float3 headRestWorldPosition;
@property (nonatomic, assign, readonly) float estimatedHeight;

+ (nullable instancetype)loadFromFile:(NSString *)filePath device:(id<MTLDevice>)device error:(NSError **)error;

- (void)resetPoseToRest;
- (void)applyNaturalArmPose;
- (void)updateWorldMatrices;
- (void)updateSpringBonesWithDeltaTime:(float)dt strength:(float)strength;
- (void)applyExpressionWeights:(const std::unordered_map<std::string, float> &)weights;

@end

NS_ASSUME_NONNULL_END
