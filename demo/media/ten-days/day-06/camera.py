"""Render Aurora One with Python 3.11 and bpy 4.3.0 in a fresh directory."""

import bpy as b, math as m, mathutils as mu
from pathlib import Path
if not b.app.background:
    raise SystemExit('Run in a separate Python process with bpy installed.')
out = Path('aurora-render')
out.mkdir()
b.ops.wm.read_factory_settings(use_empty=True)
s = b.context.scene

def mat(rgb, metal=0.5, r=0.28, em=0):
    a = b.data.materials.new(str(rgb))
    a.use_nodes = True
    p = a.node_tree.nodes.get('Principled BSDF').inputs
    p['Base Color'].default_value = (*rgb, 1)
    p['Metallic'].default_value = metal
    p['Roughness'].default_value = r
    p['Emission Color'].default_value = (*rgb, 1)
    p['Emission Strength'].default_value = em
    return a
ink = mat((0.017, 0.023, 0.045))
body = mat((0.085, 0.105, 0.15))
silver = mat((0.35, 0.38, 0.45), 0.83)
dark = mat((0.005, 0.006, 0.012), 0.1)
pink = mat((1, 0.015, 0.27), 0.3, 0.32, 2)
blue = mat((0.01, 0.86, 1), 0.25, 0.2, 3)
glass = mat((0.01, 0.032, 0.094), 0.92, 0.12)

def finish(c, w):
    o = b.context.object
    o.data.materials.append(c)
    if w:
        q = o.modifiers.new('edge', 'BEVEL')
        q.width = w
        q.segments = 4
        o.modifiers.new('norm', 'WEIGHTED_NORMAL')
    return o

def box(x, y, z, a, d, h, w, c):
    b.ops.mesh.primitive_cube_add(size=1, location=(x, y, z))
    o = b.context.object
    o.dimensions = (a, d, h)
    b.ops.object.transform_apply(location=False, rotation=False, scale=True)
    return finish(c, w)

def cyl(y, r, d, c, x=-9, z=1, n=96, w=0.4, axis=1):
    b.ops.mesh.primitive_cylinder_add(vertices=n, radius=r, depth=d, location=(x, y, z), rotation=(m.pi / 2 if axis == 1 else 0, m.pi / 2 if axis == 0 else 0, 0))
    return finish(c, w)
box(0, 5, 0, 112, 65, 81, 10, body)
for y, c in [(-25, dark), (-28, body), (36, dark), (39, ink)]:
    box(0, y, 0, 114, 5, 83, 2.4, c)
for k in [-1, 1]:
    for l in [-1, 1]:
        x, z = (k * 49, l * 34)
        cyl(-30.7, 4, 1, dark, x, z)
        cyl(-31.3, 3.1, 1, silver, x, z)
        cyl(-31.9, 1.75, 0.3, ink, x, z, 6, 0.04)
    for j in range(10):
        box(56 * k, -17 + j * 5.25, 0, 8, 2.5, 52, 1.1, ink)
for j in range(13):
    box(-37 + 5 * j, 5, 41, 2.7, 52, 6, 1, ink)
for r, y, d, c in [(34, -32, 5, ink), (31, -36, 4, silver), (30, -42, 10, ink), (30.5, -46, 2, pink), (30, -52, 9, body), (31, -60, 10, ink), (30, -68, 7, body), (32, -74, 7, ink), (28, -78, 2, silver), (27, -79, 2, dark), (24, -80, 2, body), (22, -81, 2, ink), (19, -82, 2, dark)]:
    cyl(y, r, d, c)
for j in range(64):
    a = j * m.pi / 32
    o = box(-9 + 31 * m.sin(a), -60, 1 + 31 * m.cos(a), 1.7, 9, 1.8, 0.4, body)
    o.rotation_euler.y = a
b.ops.mesh.primitive_uv_sphere_add(segments=80, ring_count=36, location=(-9, -82, 1))
o = finish(glass, 0)
o.scale = (17, 4.8, 17)
for j in range(5):
    box(39, -31, -13 + j * 4, 13, 2, 2, 0.8, ink)
box(39, -31, 18, 14, 2, 6, 1, ink)
box(39, -32, 18, 9, 1, 2, 0.45, blue)
for z, r, d, c in [(41, 11, 4, ink), (45, 9, 5, silver), (48, 8, 2, ink), (49, 5, 1, pink)]:
    cyl(7, r, d, c, 41, z, axis=2)
box(0, 5, -44, 42, 39, 9, 3, ink)
box(0, 5, -50, 51, 48, 6, 2, silver)
box(0, 5, -54, 54, 50, 4, 1, ink)
b.ops.wm.stl_export(filepath=str((out / 'Aurora-One.stl').resolve()), up_axis='Y', forward_axis='NEGATIVE_Z')
b.ops.object.text_add(location=(32, -31.1, 5), rotation=(m.pi / 2, 0, 0))
o = finish(silver, 0)
o.data.body = 'A  01'
o.data.size = 6

def aim(o, p=(0, -10, 0)):
    o.rotation_euler = (mu.Vector(p) - o.location).to_track_quat('-Z', 'Y').to_euler()

def light(p, c, power, size):
    b.ops.object.light_add(type='AREA', location=p)
    o = b.context.object
    aim(o)
    o.data.energy = power * 1050
    o.data.color = c
    o.data.shape = 'DISK'
    o.data.size = size
light((-120, -160, 160), (0.76, 0.85, 1), 750, 140)
light((120, 80, 85), (0.08, 0.85, 1), 1700, 95)
light((-125, 40, 10), (1, 0.04, 0.4), 1900, 75)
light((100, -130, 10), (0.7, 0.38, 1), 320, 110)
light((-60, -190, 0), (0.18, 0.5, 1), 160, 35)
b.ops.object.camera_add(location=(190, -336, 112))
s.camera = b.context.object
aim(s.camera, (0, -14, -4))
s.camera.data.lens = 63
s.render.engine = 'CYCLES'
s.cycles.samples = 9
s.cycles.use_denoising = True
s.render.film_transparent = True
s.render.resolution_x = 1300
s.render.resolution_y = 1030
s.render.filepath = str((out / 'model.png').resolve())
b.ops.render.render(write_still=True)
