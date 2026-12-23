# 重建袋鼠的 Blender 工程

> **袋鼠形象单独授权。** 可以为本地测试和向 lookout 提交改进重建模型。导出的 `.blend`、贴图、渲染图和动画中保留的袋鼠形象仍受[品牌素材使用条款](../../ASSETS.md)约束。将角色用于其他项目或分发模型前，请先取得书面许可。脚本本身适用[代码许可证](../../LICENSE)。

## 从随附网格生成静态工程

在干净的源码副本根目录运行以下命令。已用 macOS 上的 Blender 5.2.4 LTS 验证。其他平台可把第一行替换为本机 Blender 可执行文件路径。

```sh
BLENDER=/Applications/Blender.app/Contents/MacOS/Blender
"$BLENDER" -b -t 5 --factory-startup --python-exit-code 1 -P Tools/Roo/scene.py
```

脚本从自身目录向上两级读取 `Resources/Kangaroo.rig`，生成 `Tools/Roo/Roo.blend`。顶点颜色、部件转轴和表情位移已包含在网格里，无需原图或额外安装 Python 包。保持脚本旁没有 `motion.json`，即可得到单帧中性姿势。重复运行会覆盖同名工程，编辑后请另存。

## 调整姿势和表情

- 在 3D 视图中按 `Shift + Option + Z` 显示骨架，其他平台按 `Shift + Alt + Z`。选中 `Roo` 骨架并进入姿态模式。旋转 `Head` 会带动双耳、眼睑和嘴部，旋转 `ArmLow` 或 `ArmHigh` 会带动对应拳套。
- 在 `Roo` 的对象属性中展开「自定义属性」，将 `Jaw`（张嘴）、`Round`（圆唇）、`Wide`（展唇）、`Blink`（眨眼）、`Smile`（微笑）调到 0 至 1。五项控制会同步驱动五个网格上的 14 个形态键。恢复中性表情时全部置零。
- 制作动画时先延长时间轴结束帧。将鼠标悬停在控制值上按 `I` 插入关键帧。工程使用每秒 30 帧、正交相机和透明背景。

## 可选的原图重新采样

仅在需要重建网格数据时使用 `build_mesh.py`。另建空目录，复制两个脚本，并放入自行提供的 4096 × 4096 原始正面参考图，命名为 `Logo.jpg`。采样位置与原图轮廓对齐，裁切或改变构图会导致颜色错位。进入该目录后运行以下命令。

```sh
python3 -m venv .venv
.venv/bin/python -m pip install numpy==2.3.5 scipy==1.17.1 Pillow==12.0.0
.venv/bin/python build_mesh.py
/Applications/Blender.app/Contents/MacOS/Blender -b -t 5 --factory-startup --python-exit-code 1 -P scene.py -- --rig "$PWD/Kangaroo.rig"
```

以上版本用 Python 3.12 验证。脚本只在当前目录生成 `Kangaroo.rig` 和 `Roo.blend`，源码里的网格保持原样。背面和遮挡区域的颜色由脚本估算。
