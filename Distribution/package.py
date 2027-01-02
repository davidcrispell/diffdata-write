#!/usr/bin/env python3
"""Build and test an offline Apple silicon kit from the committed Write sources.

Run python3 Distribution/package.py from a checkout. Only the builder needs
the command line tools. --built-tree can reuse a fresh build of git archive HEAD.
"""
import argparse
import hashlib
import os
from pathlib import Path
import plistlib
import re
import shlex
import stat
import subprocess
import tempfile
import time
import zipfile


HERE = Path(__file__).resolve().parent
REPO = HERE.parent
APP = "DiffData Write.app"
FILES = {"Info.plist", "_CodeSignature/CodeResources", "MacOS/DiffDataWrite",
         "Helpers/whisper-cli", "Resources/ggml-base.en.bin",
         "Resources/Whisper-LICENSE.txt", "Resources/jfk.wav", "Resources/WeSpeaker-LICENSE.txt"}
SPEAKER_FILES = {"metadata.json", "model.mil", "analytics/coremldata.bin", "coremldata.bin", "weights/weight.bin"}
FILES.update("Resources/wespeaker.mlmodelc/" + name for name in SPEAKER_FILES)


def check(ok, message):
    if not ok:
        raise SystemExit(message)


def git(*args):
    return subprocess.check_output(["git", *args], cwd=REPO)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def build(tree, rev):
    tree.mkdir()
    subprocess.run(["tar", "-x", "-C", tree], input=git("archive", rev), check=True)
    flags = shlex.quote("-ffile-prefix-map=" + str(tree) + "=/build/diffdata-write")
    env = dict(os.environ, PATH="/usr/bin:/bin:/usr/sbin:/sbin",
               CFLAGS=flags, CXXFLAGS=flags)
    subprocess.run(["/bin/bash", "./build.sh"], cwd=tree, env=env, check=True)


def validate(tree, rev):
    sources = git("ls-tree", "-r", "--name-only", rev, "Sources").decode().splitlines()
    check(set((tree / "Sources").glob("*.swift")) == {tree / n for n in sources if n.endswith(".swift")},
          "Unexpected Swift files in the release tree.")
    for name in sources + ["start", "Info.plist", "setup-audio", "setup-speakers", "build.sh"]:
        check((tree / name).read_bytes() == git("show", rev + ":" + name),
              "Uncommitted build input: " + name)
    manifest = (tree / "Info.plist").read_bytes()
    info = plistlib.loads(manifest)
    check(info["CFBundleIdentifier"] == "org.diffdata.write" and
          info["LSMinimumSystemVersion"] == "14.0", "Review platform requirements.")
    setup = (tree / "setup-audio").read_text()
    root = APP + "/Contents/"
    with zipfile.ZipFile(tree / "build/DiffDataWrite.zip") as package:
        expected = {root + f for f in FILES}
        dirs = {str(d) + "/" for f in expected for d in Path(f).parents if d != Path(".")}
        names = package.namelist()
        check(len(names) == len(set(names)) and expected <= set(names) <= expected | dirs,
              "Unexpected application archive layout.")
        for entry in package.infolist():
            check(not stat.S_ISLNK(entry.external_attr >> 16), "Symlink in app archive.")
        check(package.read(root + "Info.plist") == manifest, "App version mismatch.")
        for name, key in [("ggml-base.en.bin", "model_sha"), ("jfk.wav", "sample_sha")]:
            digest = sha(package.read(root + "Resources/" + name))
            check(key + "=" + digest in setup.splitlines(), "Invalid " + name)
        speaker_setup = (tree / "setup-speakers").read_text().splitlines()
        for name in SPEAKER_FILES:
            digest = sha(package.read(root + "Resources/wespeaker.mlmodelc/" + name))
            check("asset " + name + " " + digest in speaker_setup, "Invalid speaker model " + name)
        for name in ["MacOS/DiffDataWrite", "Helpers/whisper-cli"]:
            data = package.read(root + name)
            check(b"/Users/" not in data and b"/var/folders/" not in data,
                  "Local build path in " + name)
    return info["CFBundleShortVersionString"], info["CFBundleVersion"]


def assemble(tree, dest, rev, version, number):
    launcher = (tree / "start").read_bytes()
    payload = (tree / "build/DiffDataWrite.zip").read_bytes()
    source = git("archive", "--format=zip", "--prefix=DiffData-Write-" + version + "-Source/",
                 rev, "--", "Sources", "Tests", "Examples/Research-Focus.json", "Examples/Research-Write.json",
                 "README.md", "Info.plist", "start", "build.sh", "setup-audio", "setup-speakers", "test.sh", "check-agents")
    values = dict(VERSION=version, BUILD=number,
                  START_SHA=sha(launcher), PACKAGE_SHA=sha(payload))

    def template(name):
        text = (HERE / name).read_text()
        return re.sub(r"@([A-Z_]+)@", lambda m: values[m[1]], text).encode()

    folder = "DiffData-Write-" + version
    modified = time.localtime((tree / "build/DiffDataWrite.zip").stat().st_mtime)[:6]
    with zipfile.ZipFile(dest, "x") as output:
        for path, mode, data in [
            ("Install.command", 0o755, template("Install.command")),
            ("Start-Here.html", 0o644, template("Start-Here.html")),
            ("Support/start", 0o755, launcher),
            ("Support/Source.zip", 0o644, source),
            ("Support/build/DiffDataWrite.zip", 0o644, payload),
        ]:
            entry = zipfile.ZipInfo(folder + "/" + path, modified)
            entry.create_system = 3
            entry.external_attr = (stat.S_IFREG | mode) << 16
            output.writestr(entry, data)
    return folder


def smoke(archive, scratch, folder):
    unpack = scratch / "Test download"
    home = scratch / "Test User"
    home.mkdir()
    subprocess.run(["/usr/bin/ditto", "-x", "-k", archive, unpack], check=True)
    kit = unpack / folder
    app = home / "Applications" / APP
    env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(home),
               CFFIXED_USER_HOME=str(home), TMPDIR=str(scratch) + "/")

    def install():
        return subprocess.run([kit / "Install.command", "--install-only"], cwd=scratch,
                              env=env, capture_output=True, text=True)

    first = install()
    check(first.returncode == 0 and "Whisper passed the local speech test." in first.stdout,
          first.stdout + first.stderr)
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--deep", app], check=True)
    for path in ["MacOS/DiffDataWrite", "Helpers/whisper-cli"]:
        binary = app / "Contents" / path
        check(subprocess.check_output(["lipo", "-archs", binary]).strip() == b"arm64",
              "Expected an arm64 executable.")
        for dep in subprocess.check_output(["otool", "-L", binary]).splitlines()[1:]:
            check(dep.strip().startswith((b"/usr/lib/", b"/System/Library/", b"@rpath/libswift")),
                  "Unexpected dependency " + repr(dep))
    original = app.stat().st_ino
    again = install()
    check(again.returncode == 0 and app.stat().st_ino == original, again.stdout + again.stderr)
    for path in ["start", "build/DiffDataWrite.zip"]:
        target = kit / "Support" / path
        with target.open("ab") as f:
            size = f.tell()
            f.write(b"x")
        bad = install()
        check(bad.returncode != 0 and "did not pass verification" in bad.stderr
              and app.stat().st_ino == original, "Did not reject modified " + path)
        with target.open("r+b") as f:
            f.truncate(size)
    print("PASS · offline install, Whisper speech sample, signatures, dependencies, reinstall and two corruption checks")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--built-tree", type=Path)
    parser.add_argument("--output", type=Path, default=REPO / "build")
    args = parser.parse_args()
    rev = git("rev-parse", "HEAD").decode().strip()
    args.output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.output.resolve(), prefix=".write-kit-") as tmp:
        scratch = Path(tmp)
        tree = args.built_tree.resolve() if args.built_tree else scratch / "clean"
        if not args.built_tree:
            build(tree, rev)
        version, number = validate(tree, rev)
        dest = args.output.resolve() / f"DiffData-Write-{version}-macOS-arm64.zip"
        check(not dest.exists(), "Output already exists: " + str(dest))
        archive = scratch / dest.name
        folder = assemble(tree, archive, rev, version, number)
        smoke(archive, scratch, folder)
        os.link(archive, dest)
        print(sha(dest.read_bytes()), dest)


if __name__ == "__main__":
    main()
