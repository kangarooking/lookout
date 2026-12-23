"""Rebuild the standalone, self-contained Roo scene with Blender 5.2.
Run Blender -b -t 5 --factory-startup -P scene.py. All input files are relative
to this script. The optional motion.json holds one world transform per part
per frame, column-major, plus the five facial controls in KEYS order.
"""
import argparse
import sys
import json
import math
from pathlib import Path
import struct
import bpy
import numpy as np
from mathutils import Matrix, Vector

HERE = Path(__file__).resolve().parent
KEYS = ('Jaw', 'Round', 'Wide', 'Blink', 'Smile')
LABELS = ('下颌开合', '圆唇', '展唇', '眨眼', '微笑')
# Artboard X right, Y down, Z toward viewer. Blender front is -Y, up is Z.
C = np.array([[.001, 0, 0, -1.6], [0, 0, -.001, 0], [0, -.001, 0, 1.6], [0, 0, 0, 1.]])
CI = np.linalg.inv(C)
ATTR = 'RooColor'
FPS = 30


def point(p):
    return Vector((C[:3, :3] @ np.asarray(p) + C[:3, 3]).tolist())


def vectors(v):
    return np.ascontiguousarray(v[:, (0, 2, 1)] * np.array([.001, -.001, -.001], np.float32))


def read_rig(path):
    with path.open('rb') as f:
        assert f.read(4) == b'ROO3', 'Unexpected mesh version'
        data = json.loads(f.read(struct.unpack('<I', f.read(4))[0]))
        parts = {d['name']: d for d in data}
        assert len(parts) == len(data)
        for d in data:
            assert not d['parent'] or d['parent'] in parts, d['name']
            assert d['indices'] % 3 == 0
            d['v'] = np.fromfile(f, '<f4', count=d['count']*28).reshape(d['count'], 7, 4)
            d['f'] = np.fromfile(f, '<u4', count=d['indices']).reshape(d['indices']//3, 3)
            assert np.isfinite(d['v']).all() and d['f'].max() < d['count']
        assert not f.read(1), 'Unexpected data after last mesh'
    return parts


def setup():
    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.context.preferences.filepaths.save_version = 0
    scene = bpy.context.scene
    scene.name = 'Roo'
    r = scene.render
    r.resolution_x = r.resolution_y = 1440
    r.resolution_percentage = 100
    r.film_transparent = True
    r.image_settings.file_format = 'PNG'
    r.image_settings.color_mode = 'RGBA'
    r.dither_intensity = 0
    r.filepath = '//frames/Roo_'
    r.fps = FPS
    r.fps_base = 1.0
    r.engine = 'CYCLES'
    scene.cycles.device = 'CPU'
    scene.cycles.samples = 8
    scene.cycles.max_bounces = 0
    scene.cycles.use_adaptive_sampling = False
    scene.cycles.use_denoising = False
    scene.cycles.filter_width = 1.0
    scene.view_settings.view_transform = 'Standard'
    scene.view_settings.look = 'None'
    scene.sync_mode = 'AUDIO_SYNC'
    scene.frame_start = 1
    camera = bpy.data.cameras.new('Front')
    cam = bpy.data.objects.new('Front', camera)
    scene.collection.objects.link(cam)
    scene.camera = cam
    camera.type = 'ORTHO'
    camera.ortho_scale = 3.6
    cam.location = point([1480, 1620, 8000])
    cam.rotation_euler = (math.pi/2, 0, 0)
    camera.passepartout_alpha = .95
    return scene


def material():
    mat = bpy.data.materials.new('Roo • Vertex Color')
    if not mat.node_tree:
        mat.use_nodes = True
    nodes = mat.node_tree.nodes
    links = mat.node_tree.links
    nodes.clear()
    color = nodes.new('ShaderNodeVertexColor')
    color.layer_name = ATTR
    color.location = (-380, 60)
    emission = nodes.new('ShaderNodeEmission')
    emission.location = (-140, 60)
    emission.inputs['Strength'].default_value = 1.
    out = nodes.new('ShaderNodeOutputMaterial')
    out.location = (100, 60)
    links.new(color.outputs['Color'], emission.inputs['Color'])
    links.new(emission.outputs[0], out.inputs['Surface'])
    return mat


def skeleton(scene, parts, weights):
    data = bpy.data.armatures.new('Roo')
    arm = bpy.data.objects.new('Roo', data)
    scene.collection.objects.link(arm)
    arm.show_in_front = True
    data.display_type = 'STICK'
    arm.select_set(True)
    bpy.context.view_layer.objects.active = arm
    bpy.ops.object.mode_set(mode='EDIT')
    root = data.edit_bones.new('Root')
    root.head = point([1600, 3200, 0])
    root.tail = point([1600, 2930, 0])
    # Local axes aligned with the artboard keep animated anisotropic scales
    # representable as location, quaternion and scale without any shear.
    lengths = {
        'Chest': (0, 0, .92), 'Head': (0, 0, .69), 'Thigh': (0, 0, -.42),
        'Tail': (-.98, 0, 0), 'LegFar': (0, 0, -.24), 'FootFar': (1.18, 0, 0),
        'FootNear': (1.19, 0, 0), 'EarLeft': (0, 0, .29), 'EarRight': (0, 0, .36),
        'ArmLow': (0, 0, -.31), 'GloveLow': (0, 0, -.42), 'ArmHigh': (.31, 0, 0),
        'GloveHigh': (0, 0, .32), 'Chin': (0, 0, -.18), 'Mouth': (.15, 0, 0),
        'LidLeft': (0, 0, -.12), 'LidRight': (0, 0, -.12),
    }
    bones = {}
    for name, part in parts.items():
        bone = data.edit_bones.new(name)
        bone.head = point(part['pivot'])
        bone.tail = bone.head + Vector(lengths.get(name, (0, 0, .16)))
        bones[name] = bone
    for name, part in parts.items():
        bones[name].parent = bones.get(part['parent'], root)
        bones[name].use_connect = False
    bpy.ops.object.mode_set(mode='OBJECT')
    for j, name in enumerate(KEYS):
        arm[name] = 0.
        lo, hi = min(0., float(weights[:, j].min())), max(1., float(weights[:, j].max()))
        arm.id_properties_ui(name).update(min=lo, max=hi, default=0., description=LABELS[j])
    return arm


def make_part(collection, mat, arm, name, part, weights):
    mesh = bpy.data.meshes.new(name)
    ob = bpy.data.objects.new(name, mesh)
    collection.objects.link(ob)
    v = part['v']
    pos = vectors(v[:, 0, :3] - np.array(part['pivot'], np.float32))
    faces = np.ascontiguousarray(part['f'], dtype=np.int32)
    mesh.vertices.add(len(pos))
    mesh.vertices.foreach_set('co', pos.ravel())
    mesh.loops.add(faces.size)
    mesh.loops.foreach_set('vertex_index', faces.ravel())
    mesh.polygons.add(len(faces))
    mesh.polygons.foreach_set('loop_start', np.arange(0, faces.size, 3, dtype=np.int32))
    mesh.update(calc_edges=True)
    mesh.shade_smooth()
    rgb = np.clip(v[:, 1, :3], 0, 1)
    linear = np.ones((len(pos), 4), np.float32)
    linear[:, :3] = np.where(rgb <= .04045, rgb/12.92, ((rgb + .055)/1.055)**2.4)
    attr = mesh.color_attributes.new(name=ATTR, type='FLOAT_COLOR', domain='POINT')
    attr.data.foreach_set('color', linear.ravel())
    mesh.color_attributes.active_color_index = 0
    mesh.color_attributes.render_color_index = 0
    mesh.materials.append(mat)
    # Each separate solid is attached rigidly to its bone. Blender's BONE
    # parent frame is at the tail, while each mesh origin is at the pivot.
    ob.parent = arm
    ob.parent_type = 'BONE'
    ob.parent_bone = name
    rest = arm.data.bones[name]
    tail = rest.matrix_local @ Matrix.Translation((0, rest.length, 0))
    ob.matrix_parent_inverse = tail.inverted() @ Matrix.Translation(point(part['pivot']))
    ob.matrix_basis = Matrix.Identity(4)
    for i, key in enumerate(KEYS):
        offsets = v[:, 2+i, :3]
        if not np.any(offsets):
            continue
        if mesh.shape_keys is None:
            ob.shape_key_add(name='Basis', from_mix=False)
        block = ob.shape_key_add(name=key, from_mix=False)
        block.data.foreach_set('co', (pos + vectors(offsets)).ravel())
        block.slider_min = min(0., float(weights[:, i].min()))
        block.slider_max = max(1., float(weights[:, i].max()))
        curve = block.driver_add('value')
        curve.keyframe_points.clear()
        driver = curve.driver
        driver.type = 'SUM'
        var = driver.variables.new()
        var.type = 'SINGLE_PROP'
        var.name = key
        var.targets[0].id = arm
        var.targets[0].data_path = f'["{key}"]'
    return ob


def add_curves(action, arm, path, values, group):
    # One curve per changing channel, no redundant keys for resting axes.
    values = np.asarray(values, dtype=np.float32)
    for i, column in enumerate(values.T):
        if np.ptp(column) < 1.e-7:
            continue
        curve = action.fcurve_ensure_for_datablock(arm, path, index=i, group_name=group)
        pts = curve.keyframe_points
        pts.add(len(column))
        xy = np.empty((len(column), 2), np.float32)
        xy[:, 0] = np.arange(1, len(column)+1)
        xy[:, 1] = column
        pts.foreach_set('co', xy.ravel())
        for p in pts:
            p.interpolation = 'LINEAR'
        curve.update()


def animate(arm, parts, frames, weights):
    raw = {}
    for name in parts:
        world = np.asarray([f[name] for f in frames], dtype=np.float64).reshape(-1, 4, 4).transpose(0, 2, 1)
        assert np.isfinite(world).all()
        assert np.allclose(world[:, 3], [0, 0, 0, 1]), name
        raw[name] = C @ world @ CI
    action = bpy.data.actions.new('Roo • MOSS')
    arm.animation_data_create().action = action
    for name, part in parts.items():
        b = arm.pose.bones[name]
        rest = np.asarray(b.bone.matrix_local)
        # World transforms operate on the original artboard, before any
        # pivot offset. Undo the parent transform and conjugate into rest axes.
        local = raw[name]
        if part['parent']:
            local = np.linalg.inv(raw[part['parent']]) @ local
        local = np.linalg.inv(rest) @ local @ rest
        keys = np.empty((len(frames), 10), np.float32)
        for i, m in enumerate(local):
            loc, quat, scale = Matrix(m.tolist()).decompose()
            if i and np.dot(keys[i-1, 3:7], quat) < 0:
                quat.negate()
            keys[i] = (*loc, *quat, *scale)
        b.rotation_mode = 'QUATERNION'
        for prop, values in [('location', keys[:, :3]), ('rotation_quaternion', keys[:, 3:7]), ('scale', keys[:, 7:])]:
            setattr(b, prop, values[0])
            add_curves(action, arm, b.path_from_id(prop), values, name)
    for i, key in enumerate(KEYS):
        arm[key] = float(weights[0, i])
        add_curves(action, arm, f'["{key}"]', weights[:, i:i+1], 'Expressions')
    arm.update_tag()
    return raw


def audio(scene, count):
    audio_path = next((p for p in (HERE/'mix.wav', HERE.parent/'sound'/'mix.wav') if p.is_file()), None)
    if audio_path is None:
        print('No demo audio supplied.')
        return
    strip = scene.sequence_editor_create().strips.new_sound('MOSS • Demo', str(audio_path), 1, 1)
    strip.sound.pack()
    assert strip.sound.packed_file and strip.sound.packed_file.size == audio_path.stat().st_size
    strip.sound.filepath = '//mix.wav'
    strip.sound.use_memory_cache = True
    strip.show_waveform = True
    scene.render.use_sequencer = True
    if count in (975, 1050):
        for t, label in [(0.42, '春天的小诗'), (7.45, '交给 Codex'), (8.733, '对 · 暂停'),
                         (10.158, '继续'), (16.543, '等一下 · 换任务'), (20.98, '交给反重力'), (23.94, '月亮的诗')]:
            scene.timeline_markers.new(label, frame=1+round(t*FPS))
        if count == 1050:
            scene.timeline_markers.new('收尾动作', frame=976)


def verify(scene, objects, parts, weights, raw):
    max_err = 0.
    n = len(weights)
    samples = sorted({0, n//4, n//2, 3*n//4, n-1, *np.argmax(weights, axis=0).tolist()})
    for i in samples:
        scene.frame_set(i+1)
        bpy.context.view_layer.update()
        for name, ob in objects.items():
            target = np.asarray(Matrix.Translation(point(parts[name]['pivot'])))
            if raw is not None:
                target = raw[name][i] @ target
            max_err = max(max_err, float(np.max(np.abs(target - np.asarray(ob.matrix_world)))))
            if ob.data.shape_keys:
                for key in ob.data.shape_keys.key_blocks[1:]:
                    assert abs(key.value - weights[i, KEYS.index(key.name)]) < 1.e-5, (name, key.name, i, key.value)
    scene.frame_set(1)
    print('Verified transforms at frames', [i+1 for i in samples], 'max. matrix error', max_err, flush=True)
    if max_err > .0001:
        print('WARNING: transform contains non-TRS components or unexpected parenting', flush=True)


def viewport(scene):
    for screen in bpy.data.screens:
        for area in screen.areas:
            if area.type != 'VIEW_3D':
                continue
            view = area.spaces.active
            view.shading.type = 'SOLID'
            view.shading.color_type = 'VERTEX'
            view.shading.light = 'FLAT'
            view.shading.show_object_outline = False
            view.shading.show_specular_highlight = False
            view.shading.background_type = 'VIEWPORT'
            view.shading.background_color = (.055, .062, .077)
            view.overlay.show_overlays = False
            view.region_3d.view_distance = 5
            view.region_3d.view_location = (0, 0, 0)
            view.region_3d.view_rotation = scene.camera.rotation_euler.to_quaternion()
            view.region_3d.view_perspective = 'CAMERA'
            view.region_3d.view_camera_zoom = 0
            view.camera = scene.camera


def main():
    parser = argparse.ArgumentParser(description='Rebuild Roo from the bundled mesh or --rig FILE.')
    parser.add_argument('--rig', type=Path, default=HERE.parents[1]/'Resources'/'Kangaroo.rig')
    options = parser.parse_args(sys.argv[sys.argv.index('--')+1:] if '--' in sys.argv else [])
    parts = read_rig(options.rig.resolve())
    path = HERE/'motion.json'
    frames = json.loads(path.read_text(encoding='utf-8')) if path.exists() else []
    weights = np.asarray([f['shapes'] for f in frames] or [[0.]*5], dtype=np.float64)
    assert weights.shape == (max(1, len(frames)), 5) and np.isfinite(weights).all()
    scene = setup()
    scene.frame_end = len(weights)
    mat = material()
    arm = skeleton(scene, parts, weights)
    collection = bpy.data.collections.new('Roo • Geometry')
    scene.collection.children.link(collection)
    objects = {k: make_part(collection, mat, arm, k, d, weights) for k, d in parts.items()}
    raw = None
    if frames:
        raw = animate(arm, parts, frames, weights)
        audio(scene, len(frames))
    verify(scene, objects, parts, weights, raw)
    viewport(scene)
    print('Roo:', len(objects), 'parts;', sum(len(o.data.vertices) for o in objects.values()),
          'vertices;', len(weights), 'frames;', len(bpy.data.shape_keys), 'shape-key meshes', flush=True)
    bpy.ops.wm.save_as_mainfile(filepath=str(HERE/'Roo.blend'), compress=True, relative_remap=False)


if __name__ == '__main__':
    main()
