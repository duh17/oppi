"""Living π in 3D: Oppi's sidebar mark as a small looping USDZ, drawn to match the app icon.

Run headless in Blender 5.2, the version this script is written for (the USD
exporter's and the Principled BSDF's argument and socket names change between
major versions; a newer Blender needs those lines re-checked first):
    blender -b --python pi-elves-gen.py -- --out pi-elves.usdz [--blend pi-elves.blend] [--fps 24]

Writes clients/apple/Oppi/Resources/pi-elves.usdz: the scene the sidebar's mark
opens from its long press (`LivingPiSceneViewController`).

Everything is read from the icon rather than retyped, so an icon change is a
re-export and nothing else:
  - `../Oppi/Resources/AppIcon.icon/Assets/1-growth … 9-elf-detail.svg` and
    `icon.json`: which cells carry a block, each block's tint (the warm cells take
    icon.json's blue gradient at their own height), which blocks are chipped (the
    layer's own polygon is their outline), where the faceted gem, the frosted
    grain and the pixel glyphs sit, the staircase of micro-cells built into the
    right leg's gap, the builder/fairy/whale pixel grids, the sparkles and the
    whale's bubble rings.
  - `SLOTS` below is `LivingPiPlanner.slots` in order: the same 16 cells and the
    mark's right-leg gap.
  - `INK` and the figures' highlights are what the icon's layers leave to the
    theme: the white cells, drawn white at half opacity in 9-elf-detail.

The icon is flat, so the depth is this script's: a block is a glass-edged prism
with a light rim, a raised face, and its detail proud of the face; the figures
are the icon's pixels extruded. Only transforms are animated, no armature: the
builder hops to the gap and sets two micro-cells, the fairy drifts with her
sparkles, the whale bobs and its bubbles rise, and the whole mark sways once per
loop. Every actor ends where it began, so the 8 s loop is seamless.
"""

import argparse
import json
import math
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

import bpy

argv = sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else []
parser = argparse.ArgumentParser()
parser.add_argument("--out", default="pi-elves.usdz")
parser.add_argument("--blend", default="")
parser.add_argument("--fps", type=int, default=24)
parser.add_argument("--stills", default="", help="also render stills of these loop seconds, e.g. 1.7,3.2 (written beside --out)")
parser.add_argument("--normals", action="store_true", help="author normals; off, RealityKit derives them")
args = parser.parse_args(argv)

LOOP = 8.0  # seconds
FPS = args.fps
FRAMES = int(round(LOOP * FPS))

# --- the icon's canvas --------------------------------------------------------

APPLE = Path(__file__).resolve().parents[1]
ICON_DIR = APPLE / "Oppi/Resources/AppIcon.icon"
ASSETS = ICON_DIR / "Assets"

PITCH_PX, CELL_PX, CORNER_PX = 97.0, 85.0, 23.0
GRID_X0 = GRID_Y0 = 227.0  # the first cell's top-left on the 1024 px canvas
PITCH = 0.03  # metres per icon pitch: the π is 18 cm wide
S = PITCH / PITCH_PX  # metres per icon pixel


def mx(px):
    """Icon pixels to metres: x right, the canvas centre on the origin (cell 3.5)."""
    return (px - 512.0) * S


def mz(py):
    """Icon pixels to metres: z up, y growing down the canvas."""
    return -(py - 512.0) * S


def cell_of(px, py):
    """The mark cell an icon pixel sits in, or None outside the 6x6 mark."""
    col = int((px - GRID_X0) // PITCH_PX) + 1
    row = int((py - GRID_Y0) // PITCH_PX) + 1
    return (col, row) if 1 <= col <= 6 and 1 <= row <= 6 else None


# --- reading the icon's layers ------------------------------------------------


def multiplied(outer, inner):
    a, b, c, d, e, f = outer
    a2, b2, c2, d2, e2, f2 = inner
    return (
        a * a2 + c * b2, b * a2 + d * b2,
        a * c2 + c * d2, b * c2 + d * d2,
        a * e2 + c * f2 + e, b * e2 + d * f2 + f,
    )


def transformed(text):
    """A 2x3 matrix from an SVG `transform` attribute (translate/scale/rotate/matrix)."""
    m = (1.0, 0.0, 0.0, 1.0, 0.0, 0.0)
    for name, body in re.findall(r"(\w+)\s*\(([^)]*)\)", text or ""):
        v = [float(n) for n in re.findall(r"-?[\d.]+(?:e-?\d+)?", body)]
        if name == "translate":
            step = (1.0, 0.0, 0.0, 1.0, v[0], v[1] if len(v) > 1 else 0.0)
        elif name == "scale":
            step = (v[0], 0.0, 0.0, v[1] if len(v) > 1 else v[0], 0.0, 0.0)
        elif name == "rotate":
            c, s = math.cos(math.radians(v[0])), math.sin(math.radians(v[0]))
            step = (c, s, -s, c, 0.0, 0.0)
        elif name == "matrix" and len(v) == 6:
            step = tuple(v)
        else:
            continue
        m = multiplied(m, step)
    return m


def applied(m, x, y):
    a, b, c, d, e, f = m
    return (a * x + c * y + e, b * x + d * y + f)


def path_points(d):
    """A path's points, for the polylines these layers draw (M/L/H/V, absolute and relative)."""
    out, cursor = [], (0.0, 0.0)
    for command, body in re.findall(r"([MmLlHhVvZz])([^MmLlHhVvZz]*)", d):
        if command in "Zz":
            continue
        numbers = [float(n) for n in re.findall(r"-?[\d.]+(?:e-?\d+)?", body)]
        if command in "Hh":
            cursor = (cursor[0] + numbers[0] if command == "h" else numbers[0], cursor[1])
            out.append(cursor)
            continue
        if command in "Vv":
            cursor = (cursor[0], cursor[1] + numbers[0] if command == "v" else numbers[0])
            out.append(cursor)
            continue
        for i in range(0, len(numbers) - 1, 2):
            x, y = numbers[i], numbers[i + 1]
            cursor = (cursor[0] + x, cursor[1] + y) if command == "l" else ((cursor[0] + x, cursor[1] + y) if command == "m" else (x, y))
            out.append(cursor)
    return out


def layer(name):
    """One layer's shapes in icon-canvas pixels, every transform applied."""
    shapes = []

    def walk(node, matrix):
        for child in node:
            tag = child.tag.split("}")[-1]
            own = transformed(child.get("transform")) if child.get("transform") else None
            here = multiplied(matrix, own) if own else matrix
            if tag == "g":
                walk(child, here)
                continue
            get = child.get
            fill, stroke = get("fill"), get("stroke")
            gradient_fill = fill is not None and fill.startswith("url(")
            if (fill in (None, "none") or gradient_fill) and stroke in (None, "none"):
                continue
            if gradient_fill:
                continue  # a sheen or a glow: the light, not the colour
            shape = {
                "fill": fill,
                "opacity": float(get("fill-opacity", get("opacity", "1")) or 1),
                "stroke": stroke,
                "stroke_width": float(get("stroke-width", "0") or 0),
            }
            if tag == "rect":
                x, y = applied(here, float(get("x", 0)), float(get("y", 0)))
                a, b, c, d = here[0], here[1], here[2], here[3]
                sx, sy = math.hypot(a, b), math.hypot(c, d)
                shape.update(tag=tag, x=x, y=y, w=float(get("width")) * sx, h=float(get("height")) * sy,
                             r=float(get("rx", 0) or 0) * sx)
            elif tag in ("circle", "ellipse"):
                x, y = applied(here, float(get("cx")), float(get("cy")))
                rx = float(get("rx", get("r", 0)))
                ry = float(get("ry", get("r", 0)))
                shape.update(tag="ellipse", x=x - rx, y=y - ry, w=2 * rx, h=2 * ry, r=0.0)
            elif tag == "path":
                points = [applied(here, x, y) for x, y in path_points(get("d", ""))]
                if len(points) < 3:
                    continue
                xs, ys = [p[0] for p in points], [p[1] for p in points]
                shape.update(tag=tag, points=points, x=min(xs), y=min(ys),
                             w=max(xs) - min(xs), h=max(ys) - min(ys), r=0.0)
            else:
                continue
            shape["cx"], shape["cy"] = shape["x"] + shape["w"] / 2, shape["y"] + shape["h"] / 2
            shapes.append(shape)

    # The layers share one outer `translate(center) scale(1.18) translate(-center)`,
    # the icon composer's zoom over the canvas. It is skipped, so every shape stays
    # in the authored 1024 px grid the cell constants (227, 97, 85) describe.
    root = ET.parse(ASSETS / name).getroot()
    outer = [child for child in root if child.tag.split("}")[-1] == "g"]
    walk(outer[0] if len(outer) == 1 else root, (1.0, 0.0, 0.0, 1.0, 0.0, 0.0))
    return shapes


def by_cell(shapes):
    """The shapes grouped by the mark cell they sit in; anything outside the mark is dropped."""
    out = {}
    for shape in shapes:
        cell = cell_of(shape["cx"], shape["cy"])
        if cell:
            out.setdefault(cell, []).append(shape)
    return out


def srgb(value):
    value = value.lstrip("#")
    return [int(value[i : i + 2], 16) / 255 for i in (0, 2, 4)]


def linear(value):
    return [c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4 for c in srgb(value)]


def hexed(channels):
    return "#%02X%02X%02X" % tuple(round(max(0.0, min(1.0, c)) * 255) for c in channels)


def lighter(colour, amount):
    return hexed([c + (1 - c) * amount for c in srgb(colour)])


def darker(colour, amount):
    return hexed([c * (1 - amount) for c in srgb(colour)])


def _linear(srgb_value):
    value = max(0.0, min(1.0, srgb_value))
    return value / 12.92 if value <= 0.04045 else ((value + 0.055) / 1.055) ** 2.4


def _srgb(linear_value):
    """Linear to the sRGB value that names the same colour, for the hex-keyed materials."""
    value = max(0.0, min(1.0, linear_value))
    return 12.92 * value if value <= 0.0031308 else 1.055 * value ** (1 / 2.4) - 0.055


# --- the mark's slots (LivingPiPlanner.slots) ---------------------------------

INK = "#EEF3FF"
SLOTS = [
    ((1, 1), "spark"), ((2, 1), "spark"), ((3, 1), "warm"), ((4, 1), "ink"), ((5, 1), "ink"), ((6, 1), "warm"),
    ((2, 2), "ink"), ((2, 3), "ink"), ((2, 4), "warm"), ((2, 5), "ink"), ((2, 6), "ink"),
    ((5, 2), "ink"), ((5, 4), "ink"), ((5, 5), "warm"), ((5, 6), "ink"), ((6, 6), "ink"),
]
GAP = (5, 3)  # the right leg's missing block: the builder's work


def warm_colours():
    """icon.json's blue gradient at each warm block's height.

    The warm blocks are one pale sand in the SVG because the icon composer fills
    that layer with a gradient: #0088FF at the canvas top fading to the
    periwinkle at 70% of its height, so a block's blue follows its row.
    """
    spec = json.loads((ICON_DIR / "icon.json").read_text())["groups"][3]["layers"][0]["fill"]["linear-gradient"]
    # Each stop is "<colorspace>:r,g,b,a"; the colorspace name carries digits.
    start = [float(n) for n in spec[0].split(":")[-1].split(",")][:3]
    stop = [float(n) for n in spec[1].split(":")[-1].split(",")][:3]
    span = 0.7 * 1024.0
    out = {}
    for (col, row), kind in SLOTS:
        if kind != "warm":
            continue
        height = GRID_Y0 + (row - 1) * PITCH_PX + CELL_PX / 2
        t = min(1.0, max(0.0, height / span))
        out[(col, row)] = hexed([start[i] + (stop[i] - start[i]) * t for i in range(3)])
    return out


WARM = warm_colours()
SPARK = {"#F5A02C": (1, 1), "#F05A2D": (2, 1)}


def tint_of(cell):
    kind = dict(SLOTS)[cell]
    if kind == "warm":
        return WARM[cell]
    if kind == "spark":
        return {v: k for k, v in SPARK.items()}[cell]
    return INK


# --- the icon's rendered colours ---------------------------------------------

_ICON = None


def icon_image():
    """AppIcon.png's pixels, sRGB-encoded as the file stores them: the composer's
    glass, sheen and translucency are in them, which the authored SVG fills (a
    flat sand, a gradient) are not."""
    global _ICON
    if _ICON is None:
        image = bpy.data.images.load(str(APPLE / "Oppi/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png"))
        _ICON = (image.size[0], image.size[1], list(image.pixels))
    return _ICON


def icon_zoom():
    """The layers' one outer `translate(center) scale(z) translate(-center)`: the
    rendered icon is drawn at that zoom, so a pixel read has to follow it."""
    root = ET.parse(ASSETS / "2-pi-mono.svg").getroot()
    outer = [child for child in root if child.tag.split("}")[-1] == "g"]
    if not outer:
        return 1.0
    matrix = transformed(outer[0].get("transform"))
    return math.hypot(matrix[0], matrix[1]) or 1.0


ZOOM = icon_zoom()


def icon_point(px, py):
    """An authored icon pixel where the rendered icon puts it."""
    return (512.0 + (px - 512.0) * ZOOM, 512.0 + (py - 512.0) * ZOOM)


def icon_colour(cell, reach=12.0, samples=5):
    """A block's face colour from the icon: the median of a small grid at its
    centre, which steps over its grain dots, glyph bars and specular spot."""
    width, height, pixels = icon_image()
    centre_x, centre_y = icon_point(
        GRID_X0 + (cell[0] - 1) * PITCH_PX + CELL_PX / 2,
        GRID_Y0 + (cell[1] - 1) * PITCH_PX + CELL_PX / 2,
    )
    reach *= ZOOM
    channels = [[], [], []]
    for i in range(samples):
        for j in range(samples):
            x = int(centre_x - reach + 2 * reach * i / (samples - 1))
            y = int(centre_y - reach + 2 * reach * j / (samples - 1))
            index = ((height - 1 - y) * width + x) * 4
            for c in range(3):
                # The buffer is sRGB-encoded; Base Color is linear.
                channels[c].append(_linear(pixels[index + c]))
    return tuple(sorted(c)[len(c) // 2] for c in channels)


# The icon's face colours are a lit, glassed result, not an albedo: used as one,
# they re-light too bright. This is the one gain to tune against a capture.
ICON_GAIN = 0.82


def face_albedo(cell):
    """The block's albedo: the icon's own colour on its face, or the layer's fill
    where the facet gem covers the face and there is none to read."""
    if gem_of(DETAIL.get(cell, [])):
        return tuple(min(1.0, c * 0.78) for c in linear(tint_of(cell)))
    return tuple(min(1.0, c * ICON_GAIN) for c in icon_colour(cell))


# --- materials ----------------------------------------------------------------


def material(colour, roughness=0.35, coat=1.0, metallic=0.0, emit=0.0, alpha=1.0, linear_colour=None):
    """A glass-edged surface. Clearcoat is UsdPreviewSurface's, so it survives the export."""
    if linear_colour is not None:
        colour = hexed([_srgb(c) for c in linear_colour])
    name = "m" + colour.lstrip("#") + "-%03d%03d%03d" % (round(roughness * 100), round(coat * 100), round(alpha * 100))
    if name in bpy.data.materials:
        return bpy.data.materials[name]
    mat = bpy.data.materials.new(name)
    mat.use_nodes = True
    bsdf = mat.node_tree.nodes["Principled BSDF"]
    rgba = (*linear(colour), alpha)
    bsdf.inputs["Base Color"].default_value = rgba
    bsdf.inputs["Roughness"].default_value = roughness
    bsdf.inputs["Metallic"].default_value = metallic
    bsdf.inputs["Coat Weight"].default_value = coat
    bsdf.inputs["Coat Roughness"].default_value = max(0.02, roughness * 0.3)
    if emit:
        bsdf.inputs["Emission Color"].default_value = (*linear(colour), 1.0)
        bsdf.inputs["Emission Strength"].default_value = emit
    if alpha < 1.0:
        bsdf.inputs["Alpha"].default_value = alpha
        mat.surface_render_method = "BLENDED"
    mat.diffuse_color = rgba
    return mat


# --- geometry -----------------------------------------------------------------


def select_only(*objects):
    bpy.ops.object.select_all(action="DESELECT")
    for obj in objects:
        obj.select_set(True)
    bpy.context.view_layer.objects.active = objects[0]


def finish(obj, name, mat, bevel=0.0, smooth_angle=None):
    obj.name = obj.data.name = name
    obj.data.materials.append(mat)
    select_only(obj)
    bpy.ops.object.transform_apply(location=False, rotation=True, scale=True)
    if bevel:
        mod = obj.modifiers.new("bevel", "BEVEL")
        mod.width, mod.segments, mod.limit_method = bevel, 2, "NONE"
        bpy.ops.object.modifier_apply(modifier=mod.name)
    if smooth_angle is None:
        bpy.ops.object.shade_flat()
    else:
        bpy.ops.object.shade_smooth()
    return obj


def prism(name, points, face, depth, mat, bevel=0.0, smooth_angle=None):
    """A polygon in the x–z plane, its face at y = -face, extruded `depth` away from the viewer."""
    count = len(points)
    # The points run counter-clockwise in the x–z plane as seen from -y, which is
    # the winding whose normal faces the viewer.
    verts = [(x, -face, z) for x, z in points] + [(x, -face + depth, z) for x, z in points]
    faces = [tuple(range(count)), tuple(range(count, 2 * count))[::-1]]
    faces += [(i, (i + 1) % count, count + (i + 1) % count, count + i) for i in range(count)]
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata(verts, [], faces)
    mesh.validate()
    mesh.update()
    obj = bpy.data.objects.new(name, mesh)
    bpy.context.collection.objects.link(obj)
    return finish(obj, name, mat, min(bevel, depth * 0.4), smooth_angle)


def rounded(w, h, r, steps=3):
    """A rounded rectangle centred on (0, 0)."""
    r = max(0.0001, min(r, min(w, h) / 2))
    points = []
    for cx, cz, start in ((w / 2 - r, h / 2 - r, 0), (-w / 2 + r, h / 2 - r, 90),
                          (-w / 2 + r, -h / 2 + r, 180), (w / 2 - r, -h / 2 + r, 270)):
        for i in range(steps + 1):
            angle = math.radians(start + 90 * i / steps)
            points.append((cx + r * math.cos(angle), cz + r * math.sin(angle)))
    return points


def block_at(cx, cz, w, h, face, depth, mat, name):
    points = [(x + cx, z + cz) for x, z in rounded(w, h, min(w, h) * 0.27)]
    return prism(name, points, face, depth, mat)


def plate(name, cx, cz, w, h, face, depth, mat, angle=0.0):
    """A plain box, its corners turned by `angle` in the x–z plane around its centre.

    Grain, glyphs, pixels, dashes and sparkles are too small to round, and their
    meshes carry absolute coordinates, so a turn has to be in the points: an
    object rotated after the fact would swing about the world origin.
    """
    x0, x1, z0, z1 = -w / 2, w / 2, -h / 2, h / 2
    points = [(x0, z0), (x1, z0), (x1, z1), (x0, z1)]
    if angle:
        ca, sa = math.cos(angle), math.sin(angle)
        points = [(cx + x * ca - z * sa, cz + x * sa + z * ca) for x, z in points]
    else:
        points = [(cx + x, cz + z) for x, z in points]
    return prism(name, points, face, depth, mat)


def join(objects, name):
    select_only(*objects)
    bpy.ops.object.join()
    obj = bpy.context.active_object
    obj.name = obj.data.name = name
    return obj


# --- the icon's per-block detail ----------------------------------------------

BASE = by_cell(layer("2-pi-mono.svg") + layer("3-warm-detail.svg") + layer("4-sparks.svg"))
DETAIL = by_cell(layer("5-detail.svg"))
BUILD = by_cell(layer("6-build.svg"))
MOTION = layer("7-motion.svg")


def gem_of(shapes):
    """The gem the icon draws on a spark block: four triangles meeting at a point."""
    triangles = [s for s in shapes if s["tag"] == "path" and len(s.get("points", [])) == 3]
    if len(triangles) < 4:
        return None
    shared = {}
    for triangle in triangles:
        for point in triangle["points"]:
            key = (round(point[0], 1), round(point[1], 1))
            shared[key] = shared.get(key, 0) + 1
    apex = max(shared, key=lambda k: shared[k])
    return {"apex": apex, "faces": [{"fill": t["fill"], "opacity": t["opacity"], "points": t["points"]} for t in triangles]}


def grain_of(shapes):
    """The icon's frosted grain: its 5.6 px white lattice (the dark twins are their shadow)."""
    return [s for s in shapes if s["tag"] == "rect" and s["fill"] == "#FFFFFF" and 4 <= s["w"] <= 6][:24]


def glyph_of(shapes):
    """The icon's pixel glyph: its 9 px squares and 2 px bars.

    The layer also carries full-face rects at opacity 0 and its grain lattice;
    neither is a glyph, so the size window and the opacity keep them out.
    """
    return [
        s for s in shapes
        if s["tag"] == "rect" and s["opacity"] > 0.05 and s["w"] >= 2 and (8 <= s["w"] <= 10 or s["h"] <= 2.5)
    ][:12]


def build_block(cell, index):
    """One block in three layers, as the icon draws it: a dark outline that
    separates it from its neighbours, a light bevel ring inside that outline,
    and the face with the icon's detail proud of it."""
    tint = tint_of(cell)
    albedo = face_albedo(cell)
    shapes = DETAIL.get(cell, [])
    base = BASE.get(cell, [])
    cx = mx(GRID_X0 + (cell[0] - 1) * PITCH_PX + CELL_PX / 2)
    cz = mz(GRID_Y0 + (cell[1] - 1) * PITCH_PX + CELL_PX / 2)
    side = CELL_PX * S
    pieces = []

    # The outline: the icon's ring is #0B0C12 at a fifth over the block's edge. A
    # chipped block keeps the layer's own outline, point for point.
    outline_colour = darker(hexed([_srgb(c) for c in albedo]), 0.55)
    chipped = [s for s in base if s["tag"] == "path" and len(s.get("points", [])) > 8]
    if chipped:
        outline = [((x - chipped[0]["cx"]) * S + cx, -(y - chipped[0]["cy"]) * S + cz) for x, y in chipped[0]["points"]]
        body = prism(f"Block{index}", outline, -0.0002, side * 0.62, material(outline_colour, roughness=0.5, coat=0.1))
    else:
        body = block_at(cx, cz, side, side, -0.0002, side * 0.62, material(outline_colour, roughness=0.5, coat=0.1), f"Block{index}")
    pieces.append(body)

    # The bevel ring: the icon's lighter edge, one pixel inside the outline.
    bevel = 1.6 * S
    pieces.append(block_at(cx, cz, side - 2 * bevel, side - 2 * bevel, 0.0003, 0.0008,
                           material(lighter(hexed([_srgb(c) for c in albedo]), 0.34), roughness=0.16, coat=0.7),
                           f"Block{index}Bevel"))

    # The face: the icon's own colour there, in the block's finish.
    gem = gem_of(shapes)
    frosted = bool(grain_of(shapes))
    face_roughness = 0.07 if gem else (0.52 if frosted else 0.4)
    face_coat = 0.9 if gem else (0.35 if frosted else 0.45)
    inset = 3.0 * S
    pieces.append(block_at(cx, cz, side - 2 * inset, side - 2 * inset, 0.0008, 0.0016,
                           material(hexed([_srgb(c) for c in albedo]), roughness=face_roughness, coat=face_coat,
                                    linear_colour=albedo),
                           f"Block{index}Face"))

    # The gem: four facets, lit and shadowed as the icon draws them.
    if gem:
        apex = (mx(gem["apex"][0]), mz(gem["apex"][1]))
        for i, facet in enumerate(gem["faces"]):
            ring = [(mx(x), mz(y)) for x, y in facet["points"]]
            dark = facet["fill"] != "#FFFFFF"
            colour = darker(tint, 0.46 if facet["opacity"] >= 0.15 else 0.62) if dark else lighter(tint, 0.4 if facet["opacity"] >= 0.2 else 0.14)
            height = 0.0011 if dark else 0.0017
            mesh = bpy.data.meshes.new(f"Gem{index}-{i}")
            mesh.from_pydata([(x, -0.001, z) for x, z in ring] + [(apex[0], -0.001 - height, apex[1])], [], [(0, 1, 2), (0, 1, 3), (1, 2, 3), (0, 2, 3)])
            mesh.update()
            obj = bpy.data.objects.new(f"Gem{index}-{i}", mesh)
            bpy.context.collection.objects.link(obj)
            obj.data.materials.append(material(colour, roughness=0.05, metallic=0.2, coat=1.0))
            pieces.append(obj)

    # The frosted grain, a matte lattice on the face: the icon's frost is a
    # texture, so in 3D it needs a different roughness to read, not just a tint.
    for j, g in enumerate(grain_of(shapes)):
        pieces.append(plate(f"Grain{index}-{j}", mx(g["cx"]), mz(g["cy"]), g["w"] * S * 0.8, g["h"] * S * 0.8,
                           0.0010, 0.0003,
                           material(hexed([_srgb(min(1.0, c * 1.22)) for c in albedo]), roughness=0.82, coat=0.0)))

    # The pixel glyph, embossed: the icon's squares and bars.
    for j, g in enumerate(glyph_of(shapes)):
        if g["fill"] == "#FFFFFF":
            colour = hexed([_srgb(min(1.0, c * 1.35)) for c in albedo])
        else:
            colour = darker(hexed([_srgb(c) for c in albedo]), 0.45)
        pieces.append(plate(f"Glyph{index}-{j}", mx(g["cx"]), mz(g["cy"]), g["w"] * S, g["h"] * S,
                           0.0013, 0.0004, material(colour, roughness=0.45, coat=0.3)))
    return pieces


# --- the scene ----------------------------------------------------------------

bpy.ops.wm.read_factory_settings(use_empty=True)
scene = bpy.context.scene
scene.render.fps = FPS
scene.frame_start, scene.frame_end = 1, FRAMES + 1  # the last sample repeats the first

root = bpy.data.objects.new("LivingPi", None)
bpy.context.collection.objects.link(root)

static_pieces = []
for index, (cell, _) in enumerate(SLOTS):
    for piece in build_block(cell, index):
        piece.parent = root
        static_pieces.append(piece)

# The right leg's gap: the icon's dashed outline around the missing block.
gap_cx = mx(GRID_X0 + (GAP[0] - 1) * PITCH_PX + CELL_PX / 2)
gap_cz = mz(GRID_Y0 + (GAP[1] - 1) * PITCH_PX + CELL_PX / 2)
dash, gap_between, dash_width = 2.5 * S, 5.5 * S, 1.7 * S  # the layer's stroke-dasharray
outline = rounded(CELL_PX * S * 0.92, CELL_PX * S * 0.92, CORNER_PX * S * 0.92, steps=8)
outline.append(outline[0])
dashes = []
for i in range(len(outline) - 1):
    (x0, z0), (x1, z1) = outline[i], outline[i + 1]
    length = math.hypot(x1 - x0, z1 - z0)
    if not length:
        continue
    step = 0.0
    while step < length:
        span = min(dash, length - step)
        dashes.append((x0 + (x1 - x0) * step / length, z0 + (z1 - z0) * step / length,
                       x0 + (x1 - x0) * (step + span) / length, z0 + (z1 - z0) * (step + span) / length))
        step += dash + gap_between
for i, (x0, z0, x1, z1) in enumerate(dashes):
    piece = plate(f"Dash{i}", gap_cx + (x0 + x1) / 2, gap_cz + (z0 + z1) / 2,
                  math.hypot(x1 - x0, z1 - z0) + dash_width, dash_width, 0.0004, 0.0006,
                  material(lighter(INK, 0.05), roughness=0.5, coat=0.3), angle=math.atan2(z1 - z0, x1 - x0))
    piece.parent = root
    static_pieces.append(piece)

# The staircase the icon builds into the gap (6-build): 18.3 px micro-cells.
STAIR_PX, STAIR_PITCH = 18.3, 22.25
stairs = [s for s in BUILD.get(GAP, []) if s["tag"] == "rect"]
stair_pieces = []
for i, s in enumerate(sorted(stairs, key=lambda s: (s["y"], s["x"]))):
    stair_pieces.append(block_at(mx(s["cx"]), mz(s["cy"]), s["w"] * S, s["h"] * S, 0.0, STAIR_PX * S * 0.7,
                                 material(s["fill"], roughness=0.2, coat=1.0), f"Stair{i}"))
    stair_pieces[-1].parent = root
    static_pieces.append(stair_pieces[-1])

# The two micro-cells the builder sets during the loop: the staircase's next steps.
NEW_STAIRS = [
    (615.0 + 3 * STAIR_PITCH + STAIR_PX / 2, 443.3 + 1 * STAIR_PITCH + STAIR_PX / 2),
    (615.0 + 2 * STAIR_PITCH + STAIR_PX / 2, 443.3 + 0 * STAIR_PITCH + STAIR_PX / 2),
]
new_stairs = []
NEW_STAIR_PLACES = []
for i, (px, py) in enumerate(NEW_STAIRS):
    # Centred on its own origin: the loop keys this object's location, and a mesh
    # that already carried the position would move twice as far.
    piece = block_at(0.0, 0.0, STAIR_PX * S, STAIR_PX * S, 0.0, STAIR_PX * S * 0.7,
                     material("#4397FF", roughness=0.2, coat=1.0), f"StairNew{i}")
    piece.location = (mx(px), 0.0, mz(py))
    piece.parent = root
    new_stairs.append(piece)
    NEW_STAIR_PLACES.append((mx(px), mz(py)))


# --- the figures: the icon's pixel grids, extruded ----------------------------


def pixel_grid(name):
    return [s for s in layer(name) if s["tag"] == "rect" and s["w"] < 20]


def build_figure(name, pixels, highlights):
    """One figure from its pixel grid: a voxel per pixel, merged by colour under one empty.

    The empty sits at the figure's centre and every voxel hangs off it, so the
    loop moves the whole figure with one transform.
    """
    centre_x = (min(mx(p["cx"]) for p in pixels) + max(mx(p["cx"]) for p in pixels)) / 2
    centre_z = (min(mz(p["cy"]) for p in pixels) + max(mz(p["cy"]) for p in pixels)) / 2
    anchor = bpy.data.objects.new(f"{name}Anchor", None)
    bpy.context.collection.objects.link(anchor)
    anchor.parent = root
    anchor.location = (centre_x, 0.0, centre_z)
    by_colour = {}
    for p in pixels:
        by_colour.setdefault(p["fill"], []).append(p)
    for colour, group in by_colour.items():
        voxels = [
            plate(f"{name}-{colour[1:]}-{i}", mx(p["cx"]) - centre_x, mz(p["cy"]) - centre_z,
                  p["w"] * S * 0.9, p["h"] * S * 0.9, 1.4 * S, 2.8 * S,
                  material(colour, roughness=0.34, coat=0.7,
                           emit=0.35 if colour in ("#EAFFF1", "#FFFFFF") else 0.0))
            for i, p in enumerate(group)
        ]
        join(voxels, f"{name}-{colour.lstrip('#')}").parent = anchor
    details = [
        plate(f"{name}Detail{i}", mx(p["cx"]) - centre_x, mz(p["cy"]) - centre_z,
              p["w"] * S * 0.7, p["h"] * S * 0.7, 1.4 * S + 0.0004, 0.0006,
              material("#FFFFFF" if p["fill"] == "#FFFFFF" else "#0B0C12", roughness=0.24, coat=0.9))
        for i, p in enumerate(highlights)
    ]
    if details:
        join(details, f"{name}-detail").parent = anchor
    return anchor, (centre_x, centre_z)


EVERY_PIXEL = pixel_grid("8-elves.svg")
EVERY_HIGHLIGHT = pixel_grid("9-elf-detail.svg")
builder_anchor, BUILDER_HOME = build_figure(
    "Builder", [p for p in EVERY_PIXEL if p["cx"] > 700], [p for p in EVERY_HIGHLIGHT if p["cx"] > 700])
fairy_anchor, FAIRY_HOME = build_figure(
    "Fairy", [p for p in EVERY_PIXEL if 480 < p["cx"] < 580], [p for p in EVERY_HIGHLIGHT if 480 < p["cx"] < 580])
whale_anchor, WHALE_HOME = build_figure(
    "Whale", [p for p in EVERY_PIXEL if p["cx"] < 300], [p for p in EVERY_HIGHLIGHT if p["cx"] < 300])

# The motion layer's halos are the one part not reproduced: a translucent sphere
# renders as nothing, and an emissive quad that takes a radial gradient's alpha as
# its opacity renders as an opaque square. The figures carry the icon's sparkle
# colours themselves instead.
# The motion layer's rings and stars: the whale's bubbles and the fairy's sparkles.
bubbles = [s for s in MOTION if s["tag"] == "ellipse" and s["w"] <= 9]
sparkles = [s for s in MOTION if s["tag"] == "path"]

bubble_objects = []
for i, b in enumerate(sorted(bubbles, key=lambda b: -b["w"])):
    bpy.ops.mesh.primitive_torus_add(major_radius=b["w"] / 2 * S, minor_radius=max(0.00012, 1.6 * S * 0.5),
                                     major_segments=16, minor_segments=6,
                                     location=(mx(b["cx"]), -0.001, mz(b["cy"])))
    ring = bpy.context.active_object
    ring.name = ring.data.name = f"Bubble{i}"
    ring.rotation_euler = (math.radians(90), 0, 0)
    ring.data.materials.append(material("#BFE3FF", roughness=0.4, coat=0.5, emit=0.4, alpha=0.6))
    ring.parent = root
    bubble_objects.append(ring)

sparkle_objects = []
for i, star in enumerate(sparkles):
    xs = [p[0] for p in star["points"]]
    ys = [p[1] for p in star["points"]]
    size = max(0.0006, min(0.0018, (max(xs) - min(xs)) * S))
    piece = plate(f"Sparkle{i}", 0.0, 0.0, size, size, 0.0002, size,
                  material("#9CF2BF", roughness=0.3, coat=0.6, emit=1.6), angle=math.radians(45))
    piece.location = (mx(sum(xs) / len(xs)), 0.0, mz(sum(ys) / len(ys)))
    piece.parent = root
    sparkle_objects.append(piece)


# --- the loop -----------------------------------------------------------------


class Keys:
    """A sparse track of (time, x, z, lift, scale) keys, eased between."""

    def __init__(self, keys):
        self.keys = sorted(keys)

    def sample(self, t):
        keys = self.keys
        if t <= keys[0][0]:
            return keys[0][1:]
        for (t0, *a), (t1, *b) in zip(keys, keys[1:]):
            if t <= t1:
                u = 0.0 if t1 == t0 else (t - t0) / (t1 - t0)
                e = u * u * (3 - 2 * u)
                return tuple(a[i] + (b[i] - a[i]) * e for i in range(4))
        return keys[-1][1:]


def key_actor(obj, keys, base_lift=0.0):
    for frame in range(1, FRAMES + 2):
        time = ((frame - 1) / FPS) % LOOP
        x, z, lift, scale = keys.sample(time)
        obj.location = (x, -(base_lift + lift), z)
        obj.scale = (scale, scale, scale)
        obj.keyframe_insert("location", frame=frame)
        obj.keyframe_insert("scale", frame=frame)


builder_x, builder_z = BUILDER_HOME
work_x, work_z = mx(615.0 + CELL_PX + 34), mz(443.3 + 1.6 * STAIR_PITCH)
key_actor(builder_anchor, Keys([
    (0.0, builder_x, builder_z, 0.0016, 1.0),
    (0.4, builder_x, builder_z, 0.0016, 1.0),
    (0.7, (builder_x + work_x) / 2, (builder_z + work_z) / 2, 0.0055, 1.06),
    (1.0, work_x, work_z, 0.0016, 1.0),
    (1.3, work_x, work_z, 0.0016, 0.92),
    (1.6, work_x - 0.0015, work_z, 0.0016, 1.06),
    (1.9, work_x, work_z, 0.0016, 0.95),
    (2.2, work_x, work_z, 0.0016, 1.0),
    (2.5, work_x + 0.001, work_z + 0.004, 0.004, 1.04),
    (2.8, work_x, work_z - 0.004, 0.0016, 0.94),
    (3.1, work_x, work_z - 0.004, 0.0016, 1.04),
    (3.4, work_x, work_z - 0.004, 0.0016, 1.0),
    (3.7, work_x, work_z - 0.004, 0.006, 1.05),
    (4.1, (builder_x + work_x) / 2, (builder_z + work_z) / 2, 0.0055, 1.02),
    (4.5, builder_x, builder_z, 0.0016, 1.0),
    (LOOP, builder_x, builder_z, 0.0016, 1.0),
]))

for i, piece in enumerate(new_stairs):
    target = NEW_STAIR_PLACES[i]
    hand = (work_x + 0.003, work_z + 0.006)
    begin = 1.2 + i * 0.95
    key_actor(piece, Keys([
        (0.0, hand[0], hand[1], 0.003, 0.0),
        (begin, hand[0], hand[1], 0.003, 0.0),
        (begin + 0.15, (hand[0] + target[0]) / 2, (hand[1] + target[1]) / 2, 0.005, 1.12),
        (begin + 0.4, target[0], target[1], 0.0, 1.0),
        (6.2 + i * 0.4, target[0], target[1], 0.0, 1.0),
        (6.5 + i * 0.4, target[0], target[1], 0.004, 1.1),
        (6.8 + i * 0.4, hand[0], hand[1], 0.005, 0.0),
        (LOOP, hand[0], hand[1], 0.005, 0.0),
    ]))

fairy_x, fairy_z = FAIRY_HOME
key_actor(fairy_anchor, Keys([
    (0.0, fairy_x, fairy_z, 0.0025, 1.0),
    (1.4, fairy_x - 0.005, fairy_z + 0.003, 0.0042, 1.06),
    (3.0, fairy_x - 0.007, fairy_z - 0.002, 0.003, 0.97),
    (4.6, fairy_x + 0.002, fairy_z - 0.005, 0.0048, 1.05),
    (6.4, fairy_x + 0.006, fairy_z + 0.002, 0.0032, 0.96),
    (LOOP, fairy_x, fairy_z, 0.0025, 1.0),
]))
for i, sparkle in enumerate(sparkle_objects):
    phase = 2 * math.pi * i / max(1, len(sparkle_objects))
    orbit = 0.005 + 0.0018 * i
    keys = []
    for step in range(7):
        t = LOOP * step / 6
        angle = phase + 2 * math.pi * step / 6
        twinkle = 0.3 + 0.7 * (0.5 + 0.5 * math.cos(2 * angle))
        keys.append((t, fairy_x + orbit * math.cos(angle), fairy_z + orbit * math.sin(angle) * 0.75,
                     0.003 + 0.002 * math.sin(angle), twinkle))
    key_actor(sparkle, Keys(keys))

whale_x, whale_z = WHALE_HOME
key_actor(whale_anchor, Keys([
    (0.0, whale_x, whale_z, 0.0016, 1.0),
    (2.0, whale_x + 0.0025, whale_z + 0.002, 0.0034, 0.98),
    (4.0, whale_x, whale_z, 0.0016, 1.0),
    (6.0, whale_x - 0.0025, whale_z - 0.002, 0.0034, 0.98),
    (LOOP, whale_x, whale_z, 0.0016, 1.0),
]))
for i, ring in enumerate(bubble_objects):
    start = (ring.location.x, ring.location.z)
    rise = 0.008 + 0.0025 * i
    keys = []
    for step in range(5):
        u = step / 4
        keys.append((LOOP * step / 4, start[0] - 0.0015 * math.sin(u * math.pi), start[1] + rise * u,
                     0.0016, 0.25 + 0.75 * math.sin(math.pi * min(1.0, u * 1.15))))
    keys.append((LOOP, start[0], start[1], 0.0016, 0.25))
    key_actor(ring, Keys(keys))

# A gentle sway, one period per loop, so the mark reads as 3D.
root.rotation_mode = "XYZ"
for frame in range(1, FRAMES + 2):
    root.rotation_euler = (0, 0, math.radians(12) * math.sin(2 * math.pi * (frame - 1) / FRAMES))
    root.keyframe_insert("rotation_euler", index=2, frame=frame)

if args.stills:
    camera = bpy.data.objects.new("Camera", bpy.data.cameras.new("Camera"))
    bpy.context.collection.objects.link(camera)
    camera.data.lens = 50
    camera.location = (0.0, -0.36, 0.0)
    camera.rotation_euler = (math.radians(90), 0, 0)
    scene.camera = camera
    light = bpy.data.objects.new("Key", bpy.data.lights.new("Key", "AREA"))
    light.data.energy, light.data.size = 14, 1.6
    light.location = (-0.25, -0.45, 0.35)
    light.rotation_euler = (math.radians(62), 0, math.radians(-30))
    bpy.context.collection.objects.link(light)
    fill = bpy.data.objects.new("Fill", bpy.data.lights.new("Fill", "AREA"))
    fill.data.energy, fill.data.size = 5, 1.8
    fill.location = (0.35, -0.4, -0.2)
    fill.rotation_euler = (math.radians(75), 0, math.radians(40))
    bpy.context.collection.objects.link(fill)
    scene.world = bpy.data.worlds.new("World")
    scene.world.use_nodes = True
    scene.world.node_tree.nodes["Background"].inputs[0].default_value = (0.05, 0.055, 0.07, 1)
    scene.world.node_tree.nodes["Background"].inputs[1].default_value = 0.3
    scene.render.engine = "BLENDER_EEVEE"
    scene.view_settings.view_transform = "Standard"
    scene.render.film_transparent = False
    scene.render.resolution_x, scene.render.resolution_y = 900, 900
    for moment in [float(v) for v in args.stills.split(",") if v.strip()]:
        scene.frame_set(1 + int(moment * FPS))
        scene.render.filepath = f"{Path(args.out).with_suffix('')}-{moment:g}.png"
        bpy.ops.render.render(write_still=True)

if args.blend:
    bpy.ops.wm.save_as_mainfile(filepath=args.blend)

bpy.ops.wm.usd_export(
    filepath=args.out,
    export_animation=True,
    export_armatures=False,
    export_uvmaps=True,
    export_normals=args.normals,
    export_lights=False,
    export_cameras=False,
    generate_preview_surface=True,
    generate_materialx_network=False,
    selected_objects_only=False,
)
print(f"wrote {args.out} frames={FRAMES} fps={FPS}")
