# VRMCam (iOS 15–17 Rootless / RootHide)

原生 Metal 3D VRM 活体数字人虚拟镜头插件，专为抖音 (`com.ss.iphone.ugc.Aweme`) 打造，零 SpringBoard 注入。

## 功能特点
- **系统「设置」内一键导入 `.vrm` / `.glb`**：打开 iPhone 系统「设置 → VRMCam 3D镜头」，直接调用系统文件选择器导入模型，支持多模型列表切换与删除。
- **原生 Metal VRM 0.x / 1.0 渲染**：内置 `.glb`/`.vrm` 解析器、骨骼蒙皮、Morph Target 表情口型混合、MToon 赛璐璐双色阶着色与轻量 Verlet SpringBone 头发物理；未导入模型时自动回退至内置 3D 测试头模。
- **Vision 零冲突实时面捕**：直接基于前置镜头帧运行 `VNDetectFaceLandmarksRequest`，驱动头部 3D 转向、左右眨眼、张嘴口型与基础表情，不与视频通话抢占摄像头。
- **Metal Compute BGRA → NV12 输出**：原生匹配抖音底层 `420f`/`420v` NV12 格式与方向，避免绿屏或拉伸。
- **背景与悬浮控制**：支持纯色演播室背景、系统相册自定义背景图或真实镜头打底，以及抖音内悬浮快切胶囊。

## 编译方式
推送至 GitHub 仓库后，自动触发 `.github/workflows/build.yml`（`macos-15-intel` + 预编译 `ldid` + `gzip` 打包），在 Actions 页面下载 `VRMCam-rootless-deb` 产物即可安装。
