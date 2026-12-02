"""Tests the add-on, and makes the GLB that tools/assetc's tests read. Run with
  blender --background --factory-startup --python-exit-code 1 --python tools/blender/test_ousia.py
"""

import contextlib
import json
import struct
import sys
import tempfile
import xml.etree.ElementTree as ElementTree
from pathlib import Path

import addon_utils
import bpy
import numpy

TOOLS = Path(__file__).parent
OUTPUT = TOOLS.parent / "assetc" / "test" / "openpbr_inputs.glb"

sys.path.insert(0, str(TOOLS))

from ousia import cache, dependencies, render, unique


def input_name(socket):
    return socket.name.lower().replace(" ", "_")


def image(name, color=(0.5, 0.5, 0.5, 1), size=2, space="Non-Color", is_float=False):
    made = bpy.data.images.new(name, size, size, alpha=True, float_buffer=is_float)
    made.colorspace_settings.name = space
    made.pixels.foreach_set(color * (size * size))
    if not is_float:
        made.file_format = "PNG"
        made.pack()
    return made


class Maker:
    """One material with an OpenPBR BSDF, on a triangle of its own."""

    def __init__(self, name):
        self.material = bpy.data.materials.new(name)
        self.material.use_backface_culling = True
        self.tree = self.material.node_tree
        self.tree.nodes.clear()
        self.output = self.add("ShaderNodeOutputMaterial")
        self.shader = self.add("ShaderNodeBsdfOpenPBR")
        self.link(self.shader.outputs[0], self.output.inputs["Surface"])
        mesh = bpy.data.meshes.new(name)
        mesh.from_pydata([(0, 0, 0), (1, 0, 0), (0, 1, 0)], [], [(0, 1, 2)])
        mesh.uv_layers.new(name="UVMap").uv.foreach_set("vector", (0, 0, 1, 0, 0, 1))
        mesh.materials.append(self.material)
        self.mesh = mesh
        bpy.context.scene.collection.objects.link(bpy.data.objects.new(name, mesh))

    def add(self, kind, **settings):
        node = self.tree.nodes.new(kind)
        for name, value in settings.items():
            setattr(node, name, value)
        return node

    def link(self, source, target):
        self.tree.links.new(source, target)

    def set(self, name, value):
        self.shader.inputs[name].default_value = value

    def texture(self, texture_image, **settings):
        return self.add("ShaderNodeTexImage", image=texture_image, **settings)

    def mapped(self, texture_image, kind):
        texture = self.texture(texture_image)
        mapping = self.add("ShaderNodeMapping")
        mapping.inputs["Location"].default_value = (0.1, 0.2, 0)
        mapping.inputs["Rotation"].default_value = (0, 0, 0.5)
        mapping.inputs["Scale"].default_value = (2, 3, 1)
        mapping.vector_type = kind
        self.link(self.add("ShaderNodeUVMap", uv_map="UVMap").outputs[0], mapping.inputs["Vector"])
        self.link(mapping.outputs[0], texture.inputs["Vector"])
        self.link(texture.outputs["Color"], self.shader.inputs["Base Color"])
        return mapping

    def turned_tangent(self, name, radians):
        rotate = self.add("ShaderNodeVectorRotate", rotation_type="AXIS_ANGLE")
        rotate.inputs["Angle"].default_value = radians
        self.link(self.add("ShaderNodeTangent", direction_type="UV_MAP").outputs[0], rotate.inputs["Vector"])
        self.link(self.add("ShaderNodeNewGeometry").outputs["Normal"], rotate.inputs["Axis"])
        self.link(rotate.outputs[0], self.shader.inputs[name])

    def normal_map(self, name, strength, texture_image):
        normal_map = self.add("ShaderNodeNormalMap")
        normal_map.inputs["Strength"].default_value = strength
        self.link(self.texture(texture_image).outputs["Color"], normal_map.inputs["Color"])
        self.link(normal_map.outputs[0], self.shader.inputs[name])
        return normal_map


def number_inputs(shader):
    """Inputs that are numbers or colours, by name, which the Zig test tells their values from."""
    found = [socket for socket in shader.inputs if socket.type in ("VALUE", "RGBA") and socket.name != "Weight"]
    return sorted(found, key=input_name)


def values(maker):
    for i, socket in enumerate(number_inputs(maker.shader)):
        value = (i + 1) / 64
        socket.default_value = (value, value / 2, value / 4, 1) if socket.type == "RGBA" else value
    maker.set("Geometry Thin Walled", True)


def every_image(maker):
    for socket in number_inputs(maker.shader):
        is_color = socket.type == "RGBA"
        # Each its own, which the Zig test knows by its name.
        texture = maker.texture(image(input_name(socket), size=4, space="sRGB" if is_color else "Non-Color"))
        maker.link(texture.outputs["Color"], socket)


def geometry(maker):
    maker.set("Coat Weight", 1)
    maker.normal_map("Geometry Normal", 0.5, image("normal", (0.5, 0.5, 1, 1)))
    maker.normal_map("Geometry Coat Normal", 1, image("coat_normal", (0.5, 0.5, 1, 1)))
    maker.set("Specular Roughness Anisotropy", 0.5)
    maker.set("Coat Roughness Anisotropy", 0.5)
    maker.turned_tangent("Geometry Tangent", 0.25)
    maker.turned_tangent("Geometry Coat Tangent", -0.75)


def channels(maker):
    """One image through a group and reroutes: colour, a mask in its alpha, two numbers."""
    group = bpy.data.node_groups.new("Textures", "ShaderNodeTree")
    for name, kind in (("Color", "NodeSocketColor"), ("Alpha", "NodeSocketFloat")):
        group.interface.new_socket(name, in_out="OUTPUT", socket_type=kind)
    inside = group.nodes.new("ShaderNodeTexImage")
    inside.image = image("shared", space="sRGB")
    inside.extension = "MIRROR"
    group_output = group.nodes.new("NodeGroupOutput")
    for name in ("Color", "Alpha"):
        group.links.new(inside.outputs[name], group_output.inputs[name])
    textures = maker.add("ShaderNodeGroup", node_tree=group)
    reroute = maker.add("NodeReroute")
    maker.link(textures.outputs["Color"], reroute.inputs[0])
    maker.link(reroute.outputs[0], maker.shader.inputs["Base Color"])
    cutoff = maker.add("ShaderNodeMath", operation="GREATER_THAN")
    cutoff.inputs[1].default_value = 0.25
    maker.link(textures.outputs["Alpha"], cutoff.inputs[0])
    maker.link(cutoff.outputs[0], maker.shader.inputs["Geometry Opacity"])
    separate = maker.add("ShaderNodeSeparateColor")
    maker.link(textures.outputs["Color"], separate.inputs[0])
    maker.link(separate.outputs["Green"], maker.shader.inputs["Specular Roughness"])
    maker.link(separate.outputs["Blue"], maker.shader.inputs["Base Metalness"])


def constants(maker):
    value = maker.add("ShaderNodeValue")
    value.outputs[0].default_value = 0.75
    math = maker.add("ShaderNodeMath", operation="MULTIPLY")
    math.inputs[1].default_value = 0.5
    maker.link(value.outputs[0], math.inputs[0])
    maker.link(math.outputs[0], maker.shader.inputs["Specular Roughness"])
    color = maker.add("ShaderNodeRGB")
    color.outputs[0].default_value = (0.25, 0.5, 0.75, 1)
    maker.link(color.outputs[0], maker.shader.inputs["Base Color"])


MADE = {
    "values": values,
    "images": every_image,
    "geometry": geometry,
    "channels": channels,
    "constants": constants,
    "mapping_point": lambda maker: maker.mapped(image("mapped"), "POINT"),
    "mapping_texture": lambda maker: maker.mapped(image("mapped"), "TEXTURE"),
    "mapping_vector": lambda maker: maker.mapped(image("mapped"), "VECTOR"),
}


def base(maker, node):
    maker.link(node.outputs["Color"], maker.shader.inputs["Base Color"])


def unsupported_node(maker):
    base(maker, maker.add("ShaderNodeTexMagic"))


def noise(maker):
    maker.link(maker.add("ShaderNodeTexNoise").outputs[0], maker.shader.inputs["Specular Roughness"])


def vertex_colors(maker):
    mix = maker.add("ShaderNodeMix", data_type="RGBA", blend_type="MULTIPLY")
    maker.link(maker.add("ShaderNodeVertexColor").outputs[0], mix.inputs[6])
    maker.link(maker.texture(image("image")).outputs[0], mix.inputs[7])
    maker.link(mix.outputs[2], maker.shader.inputs["Base Color"])


def mixed_shader(maker):
    mix = maker.add("ShaderNodeMixShader")
    maker.link(maker.shader.outputs[0], mix.inputs[1])
    maker.link(maker.add("ShaderNodeBsdfTransparent").outputs[0], mix.inputs[2])
    maker.link(mix.outputs[0], maker.output.inputs["Surface"])


def colored_number(maker):
    maker.link(maker.texture(image("image", (1, 0, 0, 1))).outputs[0], maker.shader.inputs["Specular Roughness"])


def channel_as_color(maker):
    maker.link(maker.texture(image("image")).outputs["Alpha"], maker.shader.inputs["Base Color"])


def second_uv_map(maker):
    maker.mesh.uv_layers.new(name="Second")
    maker.mapped(image("image"), "POINT")
    maker.tree.nodes["UV Map"].uv_map = "Second"


def second_uv_map_renders(maker):
    maker.mesh.uv_layers.new(name="Second").active_render = True
    base(maker, maker.texture(image("image")))


def no_uv_map(maker):
    maker.mesh.uv_layers.remove(maker.mesh.uv_layers[0])
    base(maker, maker.texture(image("image")))


def generated_coordinates(maker):
    texture = maker.texture(image("image"))
    maker.link(maker.add("ShaderNodeTexCoord").outputs["Generated"], texture.inputs["Vector"])
    base(maker, texture)


def mapping_about_x(maker):
    maker.mapped(image("image"), "POINT").inputs["Rotation"].default_value = (0.1, 0, 0)


def mapping_connected(maker):
    mapping = maker.mapped(image("image"), "POINT")
    maker.link(maker.add("ShaderNodeNewGeometry").outputs["Position"], mapping.inputs["Scale"])


def directx_normal_map(maker):
    maker.normal_map("Geometry Normal", 1, image("image")).convention = "DIRECTX"


def object_normal_map(maker):
    maker.normal_map("Geometry Normal", 1, image("image")).space = "OBJECT"


def bump(maker):
    maker.link(maker.add("ShaderNodeBump").outputs[0], maker.shader.inputs["Geometry Normal"])


def radial_tangent(maker):
    maker.set("Specular Roughness Anisotropy", 0.5)
    maker.link(maker.add("ShaderNodeTangent", direction_type="RADIAL").outputs[0], maker.shader.inputs["Geometry Tangent"])


def off_center_tangent(maker):
    maker.set("Specular Roughness Anisotropy", 0.5)
    maker.turned_tangent("Geometry Tangent", 1)
    maker.tree.nodes["Vector Rotate"].inputs["Center"].default_value = (1, 0, 0)


def thin_walled_connected(maker):
    maker.link(maker.add("ShaderNodeNewGeometry").outputs["Backfacing"], maker.shader.inputs["Geometry Thin Walled"])


def two_problems(maker):
    unsupported_node(maker)
    noise(maker)


REFUSED = [
    (unsupported_node, ["Base Color: a Magic Texture node"]),
    (noise, ["Specular Roughness: a Noise Texture node"]),
    (vertex_colors, ["Base Color: a Mix node"]),
    (mixed_shader, ["goes through a Mix Shader node"]),
    (colored_number, ["Specular Roughness: the image 'image' is coloured"]),
    (channel_as_color, ["Base Color: "]),
    (lambda maker: base(maker, maker.texture(None)), ["has no image"]),
    (lambda maker: base(maker, maker.texture(image("image", is_float=True))), ["floating-point"]),
    (lambda maker: base(maker, maker.texture(image("image", space="ACEScg"))), ["'ACEScg'"]),
    (lambda maker: base(maker, maker.texture(image("image"), extension="CLIP")), ["(Clip)"]),
    (lambda maker: base(maker, maker.texture(image("image"), projection="BOX")), ["projected (Box)"]),
    (lambda maker: maker.normal_map("Geometry Normal", 1, image("image", space="sRGB")), ["read as sRGB"]),
    (directx_normal_map, ["DirectX"]),
    (object_normal_map, ["not in tangent space"]),
    (bump, ["Geometry Normal: a Bump node"]),
    (radial_tangent, ["Geometry Tangent: a Tangent node set to Radial cannot be exported, as the game takes tangents from the UVs"]),
    (off_center_tangent, ["Center of 0"]),
    (thin_walled_connected, ["Geometry Thin Walled: a "]),
    (second_uv_map, ["uses the UV map 'Second'"]),
    (second_uv_map_renders, ["to be the one that renders"]),
    (no_uv_map, ["has no UV map"]),
    (generated_coordinates, ["a Texture Coordinate node places"]),
    (mapping_about_x, ["about X or Y"]),
    (mapping_connected, ["Scale is connected"]),
    (two_problems, ["Magic Texture", "Noise Texture"]),
]


def new_file():
    bpy.ops.wm.read_factory_settings(use_empty=True)
    addon_utils.enable("ousia", default_set=True)


def export(path, **settings):
    bpy.ops.export_scene.gltf(filepath=str(path), export_tangents=True, **settings)


def read_json(path):
    data = path.read_bytes()
    return json.loads(data[20 : 20 + struct.unpack("<I", data[12:16])[0]])


def test_export():
    new_file()
    for name, make in MADE.items():
        make(Maker(name))
    export(OUTPUT)
    exported = read_json(OUTPUT)
    assert len(exported["materials"]) == len(MADE)
    names = [entry["name"] for entry in exported["images"]]
    assert names.count("shared") == 1, names


def test_refusals():
    for make, messages in REFUSED:
        new_file()
        maker = Maker("made")
        maker.material.ousia.bake_mode = "OFF"
        make(maker)
        expect_refused("refused.glb", messages)


def expect_refused(file, messages, **settings):
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / file
        path.parent.mkdir(exist_ok=True)
        try:
            export(path, **settings)
        except RuntimeError as error:
            for message in messages:
                assert message in str(error), f"{message!r} is not in: {error}"
        else:
            raise AssertionError(f"{messages[0]!r} was not refused")
        assert not path.exists()


def test_unused_parts():
    """What a weight of 0 turns off is neither read nor stored."""
    new_file()
    maker = Maker("made")
    maker.link(maker.add("ShaderNodeTexMagic").outputs["Color"], maker.shader.inputs["Coat Color"])
    maker.link(maker.texture(image("image")).outputs[0], maker.shader.inputs["Emission Color"])
    maker.link(maker.add("ShaderNodeTangent", direction_type="RADIAL").outputs[0], maker.shader.inputs["Geometry Tangent"])
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "made.glb"
        export(path)
        assert "images" not in read_json(path)


def test_principled():
    """Other materials are left to the exporter."""
    new_file()
    maker = Maker("made")
    maker.link(maker.add("ShaderNodeBsdfPrincipled").outputs[0], maker.output.inputs["Surface"])
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "made.glb"
        export(path)
        assert "extensions" not in read_json(path)["materials"][0]



class Glb:
    """An exported file."""

    def __init__(self, path):
        self.data = path.read_bytes()
        self.json = read_json(path)
        self.binary = self.data[28 + struct.unpack("<I", self.data[12:16])[0] :]

    def view(self, index):
        view = self.json["bufferViews"][index]
        start = view.get("byteOffset", 0)
        return self.binary[start : start + view["byteLength"]]

    def attribute(self, mesh, name):
        accessor = self.json["accessors"][self.json["meshes"][mesh]["primitives"][0]["attributes"][name]]
        return numpy.frombuffer(self.view(accessor["bufferView"]), dtype=numpy.float32).reshape(accessor["count"], -1)

    def triangles(self, mesh):
        accessor = self.json["accessors"][self.json["meshes"][mesh]["primitives"][0]["indices"]]
        return numpy.frombuffer(self.view(accessor["bufferView"]), dtype=numpy.uint16).reshape(-1, 3)

    def document(self, material=0):
        extension = self.json["materials"][material]["extensions"]["OUSIA_materials_materialx"]
        elements = {element.get("name"): element for element in ElementTree.fromstring(extension["document"])}
        return Surface(self, elements, {image["file"]: image["source"] for image in extension["images"]})


class Surface:
    """A material's MaterialX."""

    def __init__(self, glb, elements, sources):
        self.glb = glb
        self.elements = elements
        self.sources = sources

    def input(self, name, of="surface"):
        return next((child for child in self.elements[of] if child.get("name") == name), None)

    def node(self, name, of="surface"):
        return self.elements[self.input(name, of).get("nodename")]

    def pixels(self, image):
        """What the image element holds, with its bottom row first."""
        source = self.sources[self.input("file", image.get("name")).get("value")]
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "image.png"
            path.write_bytes(self.glb.view(self.glb.json["images"][source]["bufferView"]))
            loaded = bpy.data.images.load(str(path))
            loaded.colorspace_settings.name = "Non-Color"
            pixels = numpy.empty(len(loaded.pixels), dtype=numpy.float32)
            loaded.pixels.foreach_get(pixels)
            shape = loaded.size[1], loaded.size[0], -1
            bpy.data.images.remove(loaded)
        return pixels.reshape(shape)


@contextlib.contextmanager
def baking():
    """Keeps bakes in a folder of their own, and counts them."""
    counts = []
    folder, run = cache.folder, render.Stage.run
    with tempfile.TemporaryDirectory() as temporary:
        cache.folder = lambda: Path(temporary)
        render.Stage.run = lambda stage, image, kind: counts.append(kind) or run(stage, image, kind)
        try:
            yield counts
        finally:
            cache.folder, render.Stage.run = folder, run


def exported(file="made.glb", **settings):
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / file
        path.parent.mkdir(exist_ok=True)
        bpy.ops.export_scene.gltf(filepath=str(path), **settings)
        return Glb(path)


def small(name, mode="AUTO"):
    maker = Maker(name)
    maker.material.ousia.bake_size = "128"
    maker.material.ousia.bake_mode = mode
    return maker


def uv_noise(maker):
    texture = maker.add("ShaderNodeTexNoise")
    maker.link(maker.add("ShaderNodeUVMap", uv_map="UVMap").outputs[0], texture.inputs["Vector"])
    return texture


def position(maker):
    maker.link(maker.add("ShaderNodeNewGeometry").outputs["Position"], maker.shader.inputs["Base Color"])


def object_of(maker):
    return next(obj for obj in bpy.data.objects if obj.data == maker.mesh)


def state():
    """What an export must leave as it was."""
    blocks = (bpy.data.meshes, bpy.data.materials, bpy.data.images, bpy.data.scenes, bpy.data.objects, bpy.data.node_groups)
    objects = [(obj.name, obj.data.name, obj.hide_render, [(slot.link, slot.material.name) for slot in obj.material_slots]) for obj in bpy.data.objects]
    modifiers = [(modifier.show_viewport, modifier.show_render) for obj in bpy.data.objects for modifier in obj.modifiers]
    return [sorted(block.name for block in blocks_of) for blocks_of in blocks], objects, modifiers, bpy.context.scene.name


def test_bake_matches():
    """Each place of the surface shows what Cycles shows there."""
    new_file()
    maker = small("made")
    position(maker)
    object_of(maker).location = (0.1, 0.2, 0.3)
    bpy.context.view_layer.update()
    with baking():
        glb = exported()
    surface = glb.document()
    image = surface.node("base_color")
    assert surface.input("file", image.get("name")).get("colorspace") == "srgb_texture"
    pixels = surface.pixels(image)
    places, uvs = glb.attribute(0, "POSITION"), glb.attribute(0, "TEXCOORD_0")
    for triangle in glb.triangles(0):
        for weights in ((1 / 3, 1 / 3, 1 / 3), (0.6, 0.2, 0.2), (0.1, 0.1, 0.8)):
            x, up, minus_y = weights @ places[triangle]
            u, v = weights @ uvs[triangle]
            found = pixels[int((1 - v) * 128), int(u * 128), :3]
            found = numpy.where(found <= 0.04045, found / 12.92, ((found + 0.055) / 1.055) ** 2.4)
            assert numpy.allclose(found, (x + 0.1, -minus_y + 0.2, up + 0.3), atol=0.02), (found, weights)


def test_bake_once():
    """A second export bakes nothing, and neither leaves anything behind."""
    new_file()
    maker = small("made")
    unsupported_node(maker)
    noise(maker)
    tile = small("tile", "TILE")
    tile.material.ousia.blend_seams = True
    base(tile, uv_noise(tile))
    object_of(maker).modifiers.new("Bevel", "BEVEL")
    before = state()
    with baking() as counts:
        first = exported(export_apply=True)
        assert counts == ["EMIT"] * 3, counts
        second = exported(export_apply=True)
        assert len(counts) == 3, counts
        assert first.data == second.data
        maker.tree.nodes["Noise Texture"].inputs["Scale"].default_value = 7
        exported(export_apply=True)
        assert len(counts) == 5, counts
    assert state() == before
    assert sorted(material["name"] for material in first.json["materials"]) == ["made", "tile"]
    assert sorted(mesh["name"] for mesh in first.json["meshes"]) == ["made", "tile"]


def test_bake_values():
    """Values over 1 become an image times a constant, flat ones numbers, and cutoffs masks."""
    new_file()
    maker = small("made")
    texture = maker.add("ShaderNodeTexNoise")
    bright = maker.add("ShaderNodeMath", operation="MULTIPLY")
    bright.inputs[1].default_value = 500
    maker.link(texture.outputs[0], bright.inputs[0])
    maker.link(bright.outputs[0], maker.shader.inputs["Emission Luminance"])
    flat = maker.add("ShaderNodeMath", operation="MULTIPLY_ADD")
    flat.inputs[1].default_value = 0
    flat.inputs[2].default_value = 0.25
    maker.link(texture.outputs[0], flat.inputs[0])
    maker.link(flat.outputs[0], maker.shader.inputs["Specular Roughness"])
    cutoff = maker.add("ShaderNodeMath", operation="GREATER_THAN")
    cutoff.inputs[1].default_value = 0.5
    maker.link(texture.outputs[0], cutoff.inputs[0])
    maker.link(cutoff.outputs[0], maker.shader.inputs["Geometry Opacity"])
    with baking():
        surface = exported().document()
    multiply = surface.node("emission_luminance")
    assert multiply.tag == "multiply"
    assert 250 < float(surface.input("in2", multiply.get("name")).get("value")) <= 500
    assert abs(float(surface.input("specular_roughness").get("value")) - 0.25) < 0.001
    assert surface.node("geometry_opacity").tag == "ifgreater"


def bump_by_x(maker):
    """Rises along X, so its normal leans toward -X."""
    bumps = maker.add("ShaderNodeBump")
    bumps.inputs["Distance"].default_value = 1
    separate = maker.add("ShaderNodeSeparateXYZ")
    maker.link(maker.add("ShaderNodeNewGeometry").outputs["Position"], separate.inputs[0])
    maker.link(separate.outputs["X"], bumps.inputs["Height"])
    maker.link(bumps.outputs[0], maker.shader.inputs["Geometry Normal"])


def test_bake_normal():
    """A bump bakes to a normal map that leans away from what rises."""
    new_file()
    maker = small("made")
    bump_by_x(maker)
    maker.mesh.uv_layers.new(name="Bake").uv.foreach_set("vector", (0, 0, 1, 0, 0, 1))
    with baking() as counts:
        surface = exported().document()
        assert counts == ["NORMAL"]
    normal = surface.node("geometry_normal")
    found = surface.pixels(surface.node("in", normal.get("name")))[20, 20, :3] * 2 - 1
    assert numpy.allclose(found, (-0.707, 0, 0.707), atol=0.03), found


def turned_bake_uvs(maker):
    """A UV map named Bake turned a quarter from the first: its U runs down Y, its V along X."""
    maker.mesh.uv_layers.new(name="Bake").uv.foreach_set("vector", (1, 0, 1, 1, 0, 0))


def test_bake_tangent_space():
    """Normals and tangents bake in the tangent space of the new UVs, which the game reads them in."""
    new_file()
    maker = small("made")
    bump_by_x(maker)
    maker.set("Specular Roughness Anisotropy", 0.5)
    turned_bake_uvs(maker)
    with baking() as counts:
        surface = exported().document()
        assert counts == ["NORMAL", "NORMAL"], counts
    normal = surface.node("geometry_normal")
    found = surface.pixels(surface.node("in", normal.get("name")))[20, 85, :3] * 2 - 1
    assert numpy.allclose(found, (0, -0.707, 0.707), atol=0.03), found
    turned = surface.node("geometry_tangent")
    assert turned.tag == "rotate3d", turned.tag
    assert abs(float(surface.input("amount", turned.get("name")).get("value")) + 90) < 1


def test_bake_tangent():
    """A tangent that is not the UVs' bakes to a direction image, and one on a Tile is refused."""
    new_file()
    maker = small("made")
    radial_tangent(maker)
    turned_bake_uvs(maker)
    with baking() as counts:
        surface = exported().document()
        assert counts == ["NORMAL"], counts
    direction = surface.node("geometry_tangent")
    assert direction.tag == "normalmap", direction.tag
    pixels = surface.pixels(surface.node("in", direction.get("name")))
    # At the middle, Radial runs along (1, -1) in X and Y; its sign does not matter.
    found = pixels[42, 85, :3] * 2 - 1
    assert numpy.allclose(numpy.abs(found), (0.707, 0.707, 0), atol=0.05), found
    new_file()
    tile = small("made", "TILE")
    radial_tangent(tile)
    with baking():
        expect_refused("made.glb", ["Geometry Tangent: a Tile follows the UVs"])
    new_file()
    tile = small("made", "TILE")
    base(tile, uv_noise(tile))
    tile.set("Specular Roughness Anisotropy", 0.5)
    with baking():
        assert exported().document().input("geometry_tangent") is None


def test_bake_groups():
    """The shader in a group, what feeds it from outside, and a reroute."""
    new_file()
    maker = small("made")
    group = bpy.data.node_groups.new("Shader", "ShaderNodeTree")
    group.interface.new_socket("Color", in_out="INPUT", socket_type="NodeSocketColor")
    group.interface.new_socket("Shader", in_out="OUTPUT", socket_type="NodeSocketShader")
    inside = group.nodes.new("ShaderNodeBsdfOpenPBR")
    group.links.new(group.nodes.new("NodeGroupInput").outputs[0], inside.inputs["Base Color"])
    group.links.new(inside.outputs[0], group.nodes.new("NodeGroupOutput").inputs[0])
    node = maker.add("ShaderNodeGroup", node_tree=group)
    reroute = maker.add("NodeReroute")
    maker.link(maker.add("ShaderNodeTexMagic").outputs[0], node.inputs[0])
    maker.link(node.outputs[0], reroute.inputs[0])
    maker.link(reroute.outputs[0], maker.output.inputs["Surface"])
    before = state()
    with baking() as counts:
        assert exported().document().node("base_color").tag == "image"
        assert counts == ["EMIT"]
    assert state() == before


def test_tiles():
    """One that does not repeat by itself is told of, and blended when asked."""
    new_file()
    maker = small("made", "TILE")
    base(maker, uv_noise(maker))
    maker.link(maker.texture(image("rough", (0.2, 0.5, 0.2, 1))).outputs["Alpha"], maker.shader.inputs["Specular Roughness"])
    with baking() as counts:
        pixels = exported().document()
        pixels = pixels.pixels(pixels.node("base_color"))
        assert pixels.shape[:2] == (128, 128)
        assert jump(pixels) > 0.03, jump(pixels)
        assert any(entry_seams()), "the seams were not noticed"
        maker.material.ousia.blend_seams = True
        surface = exported().document()
        assert jump(surface.pixels(surface.node("base_color"))) < 0.02
        # Not placed, so left as it is.
        assert surface.node("specular_roughness").tag == "extract"
        assert counts == ["EMIT"] * 2
    new_file()
    maker = small("made", "TILE")
    checker = maker.add("ShaderNodeTexChecker")
    checker.inputs["Scale"].default_value = 4
    maker.link(maker.add("ShaderNodeUVMap").outputs[0], checker.inputs["Vector"])
    base(maker, checker)
    with baking():
        exported()
        assert not any(entry_seams())


def jump(pixels):
    """How far apart the edges that meet when it repeats are."""
    return max(float(numpy.abs(pixels[0] - pixels[-1]).mean()), float(numpy.abs(pixels[:, 0] - pixels[:, -1]).mean()))


def entry_seams():
    return [json.loads((entry / cache.RESULTS_FILE).read_text())["seams"] for entry in cache.folder().iterdir()]


def test_bake_shares_meshes():
    """Copies of one object share a mesh and bake, unless the material tells them apart."""
    for read, meshes in ((unsupported_node, 1), (position, 2)):
        new_file()
        maker = small("made")
        read(maker)
        other = bpy.data.objects.new("other", maker.mesh)
        other.location = (2, 0, 0)
        bpy.context.scene.collection.objects.link(other)
        bpy.context.view_layer.update()
        before = state()
        with baking() as counts:
            glb = exported()
            assert len(counts) == meshes, counts
        assert len(glb.json["meshes"]) == len(glb.json["materials"]) == meshes
        assert all(material["name"] == "made" for material in glb.json["materials"])
        assert state() == before


def test_bake_some_faces():
    """Only the faces of what is baked get new UVs, and object materials stay the object's."""
    new_file()
    maker = small("made")
    unsupported_node(maker)
    plain = Maker("plain")
    mesh = bpy.data.meshes.new("two")
    mesh.from_pydata([(0, 0, 0), (1, 0, 0), (0, 1, 0), (0, 0, 1)], [], [(0, 1, 2), (0, 1, 3)])
    mesh.uv_layers.new(name="UVMap").uv.foreach_set("vector", (5, 5, 6, 5, 5, 6, 7, 7, 8, 7, 7, 8))
    mesh.materials.append(plain.material)
    mesh.materials.append(plain.material)
    mesh.polygons[1].material_index = 1
    obj = bpy.data.objects.new("two", mesh)
    bpy.context.scene.collection.objects.link(obj)
    obj.material_slots[1].link = "OBJECT"
    obj.material_slots[1].material = maker.material
    bpy.data.objects.remove(object_of(maker))
    bpy.data.objects.remove(object_of(plain))
    before = state()
    with baking():
        glb = exported()
    assert state() == before
    uvs = []
    for primitive in glb.json["meshes"][0]["primitives"]:
        accessor = glb.json["accessors"][primitive["attributes"]["TEXCOORD_0"]]
        uvs.append(numpy.frombuffer(glb.view(accessor["bufferView"]), dtype=numpy.float32))
    assert uvs[0].max() == 6 and uvs[1].min() >= 0 and uvs[1].max() <= 1, uvs


def test_bake_deformed():
    """Shape keys and armatures stay, and other modifiers are applied."""
    new_file()
    maker = small("made")
    unsupported_node(maker)
    obj = object_of(maker)
    obj.shape_key_add(name="Basis")
    obj.shape_key_add(name="Tall").points[2].co.y = 4
    obj.data.shape_keys.key_blocks["Tall"].value = 1
    with baking():
        glb = exported()
    assert len(glb.json["meshes"][0]["primitives"][0]["targets"]) == 1
    new_file()
    maker = small("made")
    unsupported_node(maker)
    obj = object_of(maker)
    obj.modifiers.new("Array", "ARRAY").count = 3
    armature = bpy.data.objects.new("rig", bpy.data.armatures.new("rig"))
    bpy.context.scene.collection.objects.link(armature)
    bpy.context.view_layer.objects.active = armature
    bpy.ops.object.mode_set(mode="EDIT")
    bone = armature.data.edit_bones.new("bone")
    bone.tail = (0, 0, 1)
    bpy.ops.object.mode_set(mode="OBJECT")
    armature.pose.bones["bone"].location = (9, 0, 0)
    obj.vertex_groups.new(name="bone").add([0, 1, 2], 1, "REPLACE")
    obj.modifiers.new("Armature", "ARMATURE").object = armature
    before = state()
    with baking():
        glb = exported(export_apply=True)
    assert state() == before
    assert len(glb.attribute(0, "POSITION")) == 9 and glb.attribute(0, "POSITION").max() < 4
    assert "skins" in glb.json


def test_bake_uv_maps():
    """A material that reads other UV maps than the first is baked, and a mesh with none gets one."""
    new_file()
    maker = small("made")
    second_uv_map(maker)
    unsupported = small("no_uvs")
    unsupported_node(unsupported)
    unsupported.mesh.uv_layers.remove(unsupported.mesh.uv_layers[0])
    with baking() as counts:
        glb = exported()
        assert len(counts) == 2, counts
    assert all("TEXCOORD_0" in mesh["primitives"][0]["attributes"] for mesh in glb.json["meshes"])


def view_dependent(maker):
    maker.link(maker.add("ShaderNodeLayerWeight").outputs["Fresnel"], maker.shader.inputs["Specular Roughness"])


def incoming(maker):
    maker.link(maker.add("ShaderNodeNewGeometry").outputs["Incoming"], maker.shader.inputs["Base Color"])


def animated(maker):
    noise(maker)
    scale = maker.tree.nodes["Noise Texture"].inputs["Scale"]
    scale.keyframe_insert("default_value", frame=1)


def driven_by_time(maker):
    noise(maker)
    maker.tree.nodes["Noise Texture"].inputs["Scale"].driver_add("default_value").driver.expression = "frame / 10"


def ambient_occlusion(maker):
    base(maker, maker.add("ShaderNodeAmbientOcclusion"))


def curve(maker):
    unsupported_node(maker)
    data = bpy.data.curves.new("curve", "FONT")
    data.body = "a"
    data.materials.append(maker.material)
    bpy.data.objects.remove(object_of(maker))
    bpy.context.scene.collection.objects.link(bpy.data.objects.new("text", data))


def entity(maker):
    noise(maker)
    object_of(maker)["class"] = "door"


def authored_outside(maker):
    noise(maker)
    maker.mesh.uv_layers.new(name="Bake").uv.foreach_set("vector", (0, 0, 2, 0, 0, 1))


def deformed_generated(maker):
    noise(maker)
    object_of(maker).modifiers.new("Wave", "WAVE")


def mixed_sign(maker):
    maker.set("Subsurface Weight", 1)
    subtract = maker.add("ShaderNodeMath", operation="SUBTRACT")
    subtract.inputs[1].default_value = 0.5
    maker.link(maker.add("ShaderNodeTexWhiteNoise").outputs[0], subtract.inputs[0])
    maker.link(maker.add("ShaderNodeNewGeometry").outputs["Position"], maker.tree.nodes["White Noise Texture"].inputs[0])
    maker.link(subtract.outputs[0], maker.shader.inputs["Subsurface Scatter Anisotropy"])


CANNOT_BAKE = [
    ("AUTO", view_dependent, ["Specular Roughness: the Layer Weight node depends on the view"]),
    ("TILE", view_dependent, ["depends on the view"]),
    ("UNIQUE", incoming, ["the Geometry node's Incoming depends on the view"]),
    ("AUTO", animated, ["animated"]),
    ("AUTO", driven_by_time, ["animated"]),
    ("AUTO", ambient_occlusion, ["Only Local"]),
    ("AUTO", curve, ["'text' is not a mesh"]),
    ("AUTO", entity, ["Specular Roughness must be baked; on a map"]),
    ("AUTO", mixed_shader, ["goes through a Mix Shader node"]),
    ("AUTO", thin_walled_connected, ["Geometry Thin Walled: a "]),
    ("AUTO", authored_outside, ["goes past 0..1"]),
    ("AUTO", deformed_generated, ["deformed by modifiers"]),
    ("AUTO", mixed_sign, ["above and below 0"]),
    ("AUTO", lambda maker: base(maker, maker.texture(None)), ["has no image"]),
    ("TILE", noise, ["Noise Texture node with no Vector differs between objects"]),
    ("TILE", position, ["Geometry node's Position differs between objects"]),
    ("TILE", vertex_colors, ["Color Attribute node differs between objects"]),
]


def test_cannot_bake():
    for mode, make, messages in CANNOT_BAKE:
        new_file()
        maker = small("made", mode)
        make(maker)
        before = state()
        with baking():
            expect_refused("made.glb", messages, export_apply=True)
        assert state() == before, make
    for mode in ("AUTO", "UNIQUE"):
        new_file()
        noise(small("made", mode))
        with baking():
            if mode == "AUTO":
                expect_refused("maps/made.glb", ["on a map, pick Tile, Unique, or Off"])
            else:
                exported("maps/made.glb")


def test_bake_nodes():
    """Every node that can be baked is, and is baked again when its settings change."""
    others = {"ShaderNodeVertexColor", "ShaderNodeAttribute", "ShaderNodeObjectInfo", "ShaderNodeWireframe", "ShaderNodeBevel", "ShaderNodeVectorTransform"}
    for kind in sorted(dependencies.PLAIN | dependencies.TEXTURES | others):
        new_file()
        maker = small("made")
        node = maker.add(kind)
        source = next(socket for socket in node.outputs if not socket.is_unavailable)
        # Without something that varies, constant nodes are worked out, not baked.
        varied = maker.add("ShaderNodeNewGeometry").outputs["Position"]
        for socket in node.inputs:
            if not socket.is_unavailable and socket.type in ("VALUE", "RGBA", "VECTOR"):
                maker.link(varied, socket)
                break
        add = maker.add("ShaderNodeVectorMath", operation="ADD")
        maker.link(varied, add.inputs[0])
        maker.link(source, add.inputs[1])
        maker.link(add.outputs[0], maker.shader.inputs["Base Color"])
        with baking() as counts:
            exported()
            exported()
            assert len(counts) == 1, (kind, counts)
            if kind == "ShaderNodeValToRGB":
                node.color_ramp.elements[0].position = 0.25
            elif kind == "ShaderNodeRGBCurve":
                node.mapping.curves[3].points[0].location.y = 0.5
            else:
                continue
            exported()
            assert len(counts) == 2, (kind, counts)


def test_bake_occlusion():
    new_file()
    maker = small("made")
    base(maker, maker.add("ShaderNodeAmbientOcclusion", only_local=True))
    with baking() as counts:
        exported()
        assert len(counts) == 1


def test_bake_failure():
    """Whatever goes wrong, the file is left as it was."""
    from io_scene_gltf2.blender.exp.material import materials as exporter_materials

    for module, name in ((unique, "unwrapped"), (render.Stage, "run"), (exporter_materials, "gather_material")):
        new_file()
        noise(small("made"))
        before = state()
        whole = getattr(module, name)

        def fail(*args, **settings):
            raise ValueError("made to fail")

        setattr(module, name, fail)
        try:
            with baking():
                expect_refused("made.glb", [])
        finally:
            setattr(module, name, whole)
        assert state() == before, name


test_export()
test_refusals()
test_unused_parts()
test_principled()
test_bake_matches()
test_bake_once()
test_bake_values()
test_bake_normal()
test_bake_tangent_space()
test_bake_tangent()
test_bake_groups()
test_tiles()
test_bake_shares_meshes()
test_bake_some_faces()
test_bake_deformed()
test_bake_uv_maps()
test_cannot_bake()
test_bake_nodes()
test_bake_occlusion()
test_bake_failure()
print("all passed")
