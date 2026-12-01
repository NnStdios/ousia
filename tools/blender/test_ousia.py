"""Tests the add-on, and makes the GLB that tools/assetc's tests read. Run with
  blender --background --factory-startup --python-exit-code 1 --python tools/blender/test_ousia.py
"""

import json
import struct
import sys
import tempfile
from pathlib import Path

import addon_utils
import bpy

TOOLS = Path(__file__).parent
OUTPUT = TOOLS.parent / "assetc" / "test" / "openpbr_inputs.glb"

sys.path.insert(0, str(TOOLS))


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
    maker.link(maker.add("ShaderNodeTangent", direction_type="RADIAL").outputs[0], maker.shader.inputs["Geometry Tangent"])


def off_center_tangent(maker):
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
    (radial_tangent, ["Radial"]),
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


def export(path):
    bpy.ops.export_scene.gltf(filepath=str(path), export_tangents=True)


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
        make(Maker("made"))
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "refused.glb"
            try:
                export(path)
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


test_export()
test_refusals()
test_unused_parts()
test_principled()
print("all passed")
