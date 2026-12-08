"""Guard the GitHub release contract of the already installed 3.0.6 updater."""
import json
import pathlib
import plistlib
import re
import subprocess

root = pathlib.Path(__file__).resolve().parents[1]
def read(path):
    return (root / path).read_text(encoding="utf-8")
def old(path):
    return subprocess.check_output(["git", "show", "v3.0.6:"+path], cwd=root, text=True)

pre = old("Source/Updates.swift")
post = read("Source/UpdateManifest.swift")
parser = pre[pre.index("struct AppVersion:"):pre.index("enum UpdateVerifier")]
assert parser.rstrip() == post[post.index("struct AppVersion:"):].rstrip(), "v3.0.6 manifest parser drifted"
before_key = re.search(r'officialPublicKey = Data\(base64Encoded: "([^"]+)"\)', pre)[1]
assert before_key in read("Source/Updates.swift") and before_key in read("Tools/verify-prepared-release.swift")
current_version = plistlib.loads((root/"Source/Info.plist").read_bytes())["CFBundleShortVersionString"]
assert tuple(map(int, current_version.split("."))) >= (4, 0, 0)
for name in ("Info.plist", "HelperInfo.plist"):
    before = plistlib.loads(old("Source/"+name).encode())
    after = plistlib.loads((root/"Source"/name).read_bytes())
    assert after["CFBundleIdentifier"] == before["CFBundleIdentifier"]
    assert after["CFBundleShortVersionString"] == current_version
    assert int(after["CFBundleVersion"]) > int(before["CFBundleVersion"])
assert (root/"package.command").read_bytes() == old("package.command").encode(), "existing packaging contract changed"
labels = json.loads(read("Localization/en.json"))
for file in (root/"Localization").glob("*.json"):
    data = json.loads(file.read_text(encoding="utf-8"))
    assert labels.keys() == data.keys(), file
    for key, val in labels.items():
        assert sorted(re.findall(r"\{\d+\}",val)) == sorted(re.findall(r"\{\d+\}",data[key])), (file,key)
print("PASS: exact 3.0.6 parser, public signing key, bundle identifiers, package script and translations")
