"""Verify the packed iPhone application and the binary glTF test artifact."""
import json
import struct
import sys
import zipfile
import plistlib
from pathlib import Path

ipa, glb, room_glb = map(Path, sys.argv[1:])
with zipfile.ZipFile(ipa) as archive:
    app = "Payload/FaceIDLocal.app/"
    info = plistlib.loads(archive.read(app + "Info.plist"))
    assert info["CFBundleIdentifier"] == "uz.maktab.faceid.ios"
    assert info["CFBundleShortVersionString"] == "1.3.1" and info["CFBundleVersion"] == "5"
    assert info["UIFileSharingEnabled"]
    assert info["NSCameraUsageDescription"]
    for model in ("yunet", "sface", "pad"):
        assert archive.getinfo(app + model + ".onnx").file_size > 100_000
    assert archive.getinfo(app + "FaceIDLocal").file_size > 50_000
data = glb.read_bytes()
magic, version, length, json_size, typ = struct.unpack_from("<IIIII", data)
assert (magic, version, length, typ) == (0x46546C67, 2, len(data), 0x4E4F534A)
scene = json.loads(data[20:20+json_size])
binary_size, binary_type = struct.unpack_from("<II", data, 20+json_size)
assert binary_type == 0x004E4942 and binary_size == len(data)-28-json_size
assert scene["accessors"][2]["count"] // 3 >= 1_000_000
assert scene["asset"]["extras"]["scan"] == "visible RGB-D surface"
for view in scene["bufferViews"]:
    assert view["byteOffset"] % 4 == 0 and view["byteOffset"]+view["byteLength"] <= binary_size
print(f"Verified IPA manifest and bundled models. Synthetic GLB {scene['accessors'][2]['count'] // 3:,} triangles.")

room_data = room_glb.read_bytes()
magic, version, length, json_size, typ = struct.unpack_from("<IIIII", room_data)
assert (magic, version, length, typ) == (0x46546C67, 2, len(room_data), 0x4E4F534A)
room = json.loads(room_data[20:20 + json_size])
extras = room["asset"]["extras"]
assert (extras["scan"], extras["triangles"], extras["texturedTriangles"]) == ("textured LiDAR scene", 2, 1)
assert [surface["kind"] for surface in extras["landmarks"]] == ["door", "window", "cabinet", "bed", "sofa", "television"]
assert all(len(surface["transform"]) == 16 for surface in extras["landmarks"])
assert len(room["meshes"][0]["primitives"]) == 2
binary_size, binary_type = struct.unpack_from("<II", room_data, 20 + json_size)
assert binary_type == 0x004E4942 and binary_size == len(room_data) - 28 - json_size
assert room["buffers"][0]["byteLength"] == binary_size
for view in room["bufferViews"]:
    assert view["byteOffset"] % 4 == 0 and view["byteOffset"] + view["byteLength"] <= binary_size
for primitive in room["meshes"][0]["primitives"]:
    position = room["accessors"][primitive["attributes"]["POSITION"]]
    uv = room["accessors"][primitive["attributes"]["TEXCOORD_0"]]
    assert position["count"] == uv["count"] == 3
    assert position["bufferView"] == uv["bufferView"]
    assert room["bufferViews"][position["bufferView"]]["byteStride"] == 20
    assert (position["byteOffset"], uv["byteOffset"]) == (0, 12)
image = room["bufferViews"][room["images"][0]["bufferView"]]
start = 28 + json_size + image["byteOffset"]
assert room_data[start:start + 2] == b"\xff\xd8"
print("Verified textured room GLB, accessor layout and embedded JPEG.")
