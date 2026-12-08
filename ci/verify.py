"""Verify the packed iPhone application and the binary glTF test artifact."""
import json
import struct
import sys
import zipfile
import plistlib
from pathlib import Path

ipa, glb = map(Path, sys.argv[1:])
with zipfile.ZipFile(ipa) as archive:
    app = "Payload/FaceIDLocal.app/"
    info = plistlib.loads(archive.read(app + "Info.plist"))
    assert info["CFBundleIdentifier"] == "uz.maktab.faceid.ios"
    assert info["CFBundleShortVersionString"] == "1.1.0" and info["CFBundleVersion"] == "2"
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
