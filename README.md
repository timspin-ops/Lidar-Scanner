# LumaScan — Native iOS LiDAR 3D Scanner

**LumaScan** is a native iOS 17+ LiDAR 3D scanning studio built with SwiftUI, ARKit, Metal, SceneKit, and Apple Vision. Everything runs 100% on-device with no subscriptions or cloud uploads.

## Key Features
- **Guided Live LiDAR Capture (Metal + ARKit):**
  - Real-time 6DoF pose tracking with camera breadcrumb trail
  - Live **Coverage Heatmap** & **Point Cloud** overlays showing scanned vs. sparse regions
  - **360° Orbital Coverage Ring** (12 sectors + Low/Mid/Top elevation indicators)
  - Live **Distance Gauge** (ideal range) and **Motion Speed Coach**
- **Point Cloud & Welded 3D Mesh Reconstruction:**
  - Confidence-weighted spatial voxel accumulator (`SpatialVoxelGrid`) with statistical outlier filtering
  - Chunk-seam vertex welding (`MeshBuilder`) & sharpness-weighted RGB keyframe texturing (`MeshTexturer`)
- **Automatic Object Isolation & Watertight Cut-Healing:**
  - Removes floor, walls, ceiling, and tables via ARKit semantic classification + RANSAC horizontal support-plane detection + Vision foreground subject detection (`VNGenerateForegroundInstanceMaskRequest`) + 3D connected-component clustering
  - Automatically detects open boundary edge loops from floor/background cuts, caps planar bases, ear-clips organic holes, smooths interior patches, and inpaints vertex colors (`MeshHealer`)
- **Targeted Heal / Rescan Mode:**
  - Tap any weak/blurry spot on the 3D Quality Map, relocalize using the saved `ARWorldMap`, capture fresh close-up LiDAR frames inside the green Heal sphere, and fuse the high-res patch seamlessly into the model (`HealFusionEngine`)
- **Exports & AR Preview:**
  - Native **USDZ** (with AR Quick Look), **OBJ** (vertex-colored), **Binary STL** (millimeter-scaled for 3D printing), and **PLY** (RGB point cloud)

## Requirements
- **Capture Device:** iPhone 12 Pro / 13 Pro / 14 Pro / 15 Pro / 16 Pro (or newer LiDAR iPhone / iPad Pro) running iOS 17.0+
- **Building & Deploying from Windows:** See [TESTFLIGHT_SETUP.md](./TESTFLIGHT_SETUP.md) for the GitHub Actions + TestFlight workflow.
