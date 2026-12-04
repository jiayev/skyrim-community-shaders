# Physical Sky 中云（Altocumulus / Altostratus）架构与物理设计

本架构将中云重做为与混合低云同源的物理大气模块：共享球壳曲率、物理加权矩列图、世界米制坐标、“同图同云”快照往返、共享三维噪声族（`NoiseVoxel.dds` + `CloudWorley.dds`）及 Delta-Eddington + 14 方向离散纵标辐射传输框架，同时针对中云浅壳、240 km 地平线跨度、混合相（过冷水生成顶 + 风切变冰幡）与低太阳角仰照特性做专门建模。

## 1. 气象形态覆盖与双窗物理天气图

中云支持 10 个基于 WMO-No. 407 与 CLEX/ARM/CloudSat 实测统计（Fleishauer 2002、Carey 2008、Zhang 2010、Barrett 2020）标定的预设（[CloudSpeciesPresets.cpp](../../src/Features/PhysicalSky/CloudSpeciesPresets.cpp)）：

- `Mixed middle clouds`（混合中云）
- `Altostratus translucidus`（透光高层云，$\tau \approx 2\text{–}12$）与 `Altostratus opacus`（蔽光高层云，$\tau \approx 18\text{–}45$）
- `Altocumulus stratiformis (perlucidus)`（透光鱼鳞高积云，$\tau \approx 0.8\text{–}7$）与 `Altocumulus stratiformis (opacus)`（蔽光层状高积云）
- `Altocumulus undulatus`（弯曲重力波云带与垂直云底起伏）
- `Altocumulus lacunosus`（下沉蒸发穿孔网洞）
- `Altocumulus lenticularis`（山脉背风驻波层流透镜，支持 `laminarStacking` 叠片与 `windAdvectionScale` 驻波悬停）
- `Altocumulus castellanus`（共同平底上发育的高空对流塔列）
- `Altocumulus floccus (with virga)`（孤立高空絮团与风切变弯钩冰幡）

**双窗滚动世界锚定列图**（[CloudWeather.h](../../src/Features/PhysicalSky/CloudWeather.h)、[MidCloudGenerate.cs.hlsl](../../features/Physical%20Sky/Shaders/PhysicalSky/MidCloudGenerate.cs.hlsl)）：

- **Near 窗**覆盖 48 × 48 km，分辨率 1024²，按 3 km 的整纹素步长滚动。
- **Far 窗**覆盖 256 × 256 km，分辨率 512²，按 16 km 滚动。每个 500 m 方格的 2 × 2 子样本由四个 GPU 线程并行计算，在完成覆盖阈值和云种形态计算后平均柱矩。近窗外侧 3 km 混合两窗的柱矩。
- 每窗的几何、材质和冰幡深度共用采样位置，`SceneBlend` 线性混合加权矩。
    - Map A（`Geo`，`RGBA16F`）包含 `R = F`、`G = F · (zBaseOffset / 4000 m + 0.5)`、`B = F · thickness / 4000 m` 和 `A = B · opticalDensity`。光学密度通过 `A / B` 重建，`A` 在缩放或混合时保留柱消光总量。
    - Map B（`Mat`，`RGBA16F`）包含 `F` 加权的侵蚀、As/Ac 形态、冰幡强度和冰相比例。
    - Map C（`Virga`，`R16F`）包含 `F · virgaDepth / 2000 m`。低强度冰幡可以维持同样的下落距离。
- 实时天气图可切换近窗和远窗。保存按钮导出近窗快照，`mid-column-v2` 将独立冰幡深度写入 `MidWeatherVirga.dds`。导入 `mid-column-v1` 时，从原材质 B 通道恢复原有冰幡深度，并将光学密度换算为柱消光矩。
- 64² `RGBA32F` 保守空区金字塔纳入冰幡深度和风切变的水平外扩。视线继续在整层的采样网格上跳过空区。 [边界计算](../../features/Physical%20Sky/Shaders/PhysicalSky/MidCloudBounds.cs.hlsl)

## 2. 三维混合相塑形与风切变冰幡

三维密度重建（[MidCloud.hlsli](../../features/Physical%20Sky/Shaders/PhysicalSky/MidCloud.hlsli)）与低云共用 `WeatherCloudAltitude` 球壳曲率与 `TexWeatherWorley` / `NoiseVoxel`（按 `CameraProj` 像素足迹 MIP 过滤）：

- 中云的覆盖输入控制背景饱和亏缺。区域场提供中层水汽、抬升和独立的不稳定度。在有限波包中，垂直位移越过局地亏缺的部分形成液水。相邻波峰能有不同的弯曲和间距，湿度升高时云脊变宽，部分晴缝闭合。程序使用归一化位移，生成层厚度与塔高使用米。[观测与对照实验](middle-cloud-observations.md)
- 高层云的饱和深度和云底起伏共同改变水柱。透光幕还包含较短的含水起伏。浅高积云中的局地抬升和干空气混入使单元之间保留不等量的薄液水。波后残留液水以独立的薄柱加入覆盖、厚度和消光矩，因而透明云缘可以伸出母云。
- 堡状云在湿润汇聚带上形成共同基座，受上方稳定层约束。布局中的 `stabilityBias` 范围为 −1 至 +1，前者促进高架上升，后者抑制塔体。旧布局默认为零。已有塔高、波强、胞状强度和区域天气权重继续限定每种预设的形态。
- 浅高积云的液相在上部更浓密。荚状云的叠片随水平覆盖逐渐变窄、向外缘弯曲，并由 `laminarStacking` 控制叠层强度。
- 冰幡的程序源强受母云柱消光、冰相和最大冰幡强度共同约束。局地源强相对较弱时下落距离较短。已有切变反向查找从云下位置追溯到母柱。手绘布局继续使用其材质和落距通道。[中云密度重建](../../features/Physical%20Sky/Shaders/PhysicalSky/MidCloud.hlsli)
- **分离相态光学**：生成层按 `glaciation` 分离过冷水消光（Draine Mie，$g \approx 0.85$）与冰晶消光（双 HG 冰晶相函数，$g \approx 0.76$）；太阳华/虹彩仅由过冷水光学深度门控。

## 3. 浅 3D 耦合辐射传输与 PT 校准（`MiddleTransport`）

[MiddleTransport.cpp](../../src/Features/PhysicalSky/MiddleTransport.cpp)、[MiddleTransportScene.cs.hlsl](../../features/Physical%20Sky/Shaders/PhysicalSky/MiddleTransportScene.cs.hlsl) 与 [MiddleTransport.cs.hlsl](../../features/Physical%20Sky/Shaders/PhysicalSky/MiddleTransport.cs.hlsl) 复用低云 `WeatherAngular::MakeOperator` 14 方向算子与 `WeatherNarrowPhase` LUT，并针对浅壳大纵横比做两项核心适配：

- **3 级嵌套浅 3D 网格**：水平跨度 L0 = 240 km、L1 = 64 km、L2 = 16 km，纵向 8 层紧贴活跃 `[midBottom, midTop]`（日光 `32×32×8`，天空 `16×16×8`，总显存 < 4 MiB，分帧摊销）。
- **各向异性精确扫描**：
    - 10 条非水平方向在 TGSM 内逐 Z 层按精确物理水平偏移 $\Delta\vec{x} = (\Delta_z / \Delta_{xy})\,\text{ax}_{xy}$ 双线性推进；
    - 4 条水平方向在单步内用 8 层 Thomas 三对角耦合方程同时求解水平消光与垂直锥逃逸（$\mu_h = 0.20$），在任意纵横比（1:1 至 1:1000）下保持无条件稳定与白炉能量守恒（实测误差 +0.4%），彻底消除薄云水平陷阱与日落仰照过曝。
- **长距日影与双向耦合**：`InjectMidSolar` 沿弯曲地球太阳射线（支持负仰角日落仰照与低云掠射阴影）输出 `MiddleSolarDepth`（严格跳过近场 300 m），主视线仅需 2 步局部 Map-A 浮雕探针即可实现零双重计数的 0–240 km 自阴影；`BuildMidSkyBoundary` 在 8 个中云海拔投影 8 频带方向性天空光，并融合上层卷云衰减与下方低云顶漫反射反照；薄云末端套用 `MiddleForwardSkyCorrection`。
- **PT 校准结果**：对比无偏 3D Monte-Carlo 路径追踪，天光环境全测试集（$\tau = 0.8\text{–}30$ + 低云反照 + 白炉）中位误差 **7.1%**（白炉 **+0.4%**）；日光全测试集（$\tau = 0.5\text{–}35$、液/冰/混合相、日落负仰角仰照及 3D 破碎胞/堡状塔）中位误差 **17.3%**，薄云与厚幕基准误差均在 **~1–15%** 区间。
