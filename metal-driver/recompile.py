#!/usr/bin/env python3
"""Recompiles the XeniOS graphics sources against the stand-in emulator headers.
usage: recompile.py <xenios build dir> <shim include dir> <object out dir>"""
import glob, os, re, shlex, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
build, shim, out = sys.argv[1:4]
os.makedirs(out, exist_ok=True)

def patched_sources():
    """Applies patches/*.patch to copies of the sources they change (the XeniOS tree stays as it
    is). Returns {path below the XeniOS root: patched copy}. One patch per source file."""
    home = re.search(r"CMAKE_HOME_DIRECTORY:INTERNAL=(.*)", open(os.path.join(build, "CMakeCache.txt")).read())[1]
    copies = {}
    for patch in sorted(glob.glob(os.path.join(os.path.dirname(os.path.abspath(__file__)), "patches", "*.patch"))):
        name = re.search(r"^\+\+\+ b/(\S+)", open(patch).read(), re.M)[1]
        copy = os.path.join(os.path.abspath(out), "patched", name)
        os.makedirs(os.path.dirname(copy), exist_ok=True)
        subprocess.run(["patch", "-s", "-o", copy, os.path.join(home, name), patch], check=True)
        copies[os.path.join(home, name)] = copy
        print("patched", name)
    return copies
patched = patched_sources()

SKIP = ("trace_", "shader_compiler_main", "spirv_to_dxil", "metal_trace_dump")
jobs = []
for target in ("xenia-gpu", "xenia-gpu-metal", "xenia-ui-metal"):
    text = subprocess.run(["ninja", "-C", build, "-t", "commands", target], capture_output=True, text=True).stdout
    for line in text.splitlines():
        if " -c " not in line or f"CMakeFiles/{target}.dir/" not in line:
            continue
        args = shlex.split(line.split(" && ")[0])
        source = args[-1]
        if not source.endswith((".cc", ".mm")) or any(s in os.path.basename(source) for s in SKIP):
            continue
        if f"/{target}.dir/" not in args[args.index("-o") + 1]:
            continue
        # The presenter comes from the built library, except for the files patched here.
        if target == "xenia-ui-metal" and os.path.normpath(source) not in patched:
            continue
        obj = os.path.join(out, target + "__" + os.path.basename(source) + ".o")
        cleaned, skip = [], 0
        for a in args[1:-1]:
            if skip: skip -= 1; continue
            if a in ("-MT", "-MF", "-o"): skip = 1; continue
            if a in ("-MD", "-c", "-g") or a.startswith("-flto"): continue
            cleaned.append(a)
        # Xcode replaces its versioned SDK folders on update; a build tree configured with an
        # older one still names it. Use the installed SDK of the same platform then.
        for i, a in enumerate(cleaned[:-1]):
            if a == "-isysroot" and not os.path.isdir(cleaned[i + 1]):
                platform = "iphoneos" if "iPhoneOS" in cleaned[i + 1] else "macosx"
                cleaned[i + 1] = subprocess.run(["xcrun", "--sdk", platform, "--show-sdk-path"],
                                                capture_output=True, text=True).stdout.strip()
        compiled = patched.get(os.path.normpath(source), source)
        # A patched copy still finds the headers next to the original.
        beside = [] if compiled == source else ["-I" + os.path.dirname(source)]
        jobs.append((compiled, obj, [args[0], "-I" + shim, *cleaned, *beside, "-c", compiled, "-o", obj]))
def run(job):
    source, obj, cmd = job
    if os.path.exists(obj) and os.path.getmtime(obj) > max(os.path.getmtime(source), newest_shim):
        return source, 0, ""
    r = subprocess.run(cmd, cwd=build, capture_output=True, text=True)
    return source, r.returncode, r.stderr
newest_shim = max(os.path.getmtime(os.path.join(d, f)) for d, _, fs in os.walk(shim) for f in fs)
failed = 0
with ThreadPoolExecutor(12) as pool:
    for source, code, err in pool.map(run, jobs):
        if code:
            failed += 1
            errors = [l for l in err.splitlines() if "error:" in l][:6]
            print("FAIL", os.path.basename(source)); print("\n".join("   " + e[-230:] for e in errors))
print(f"{len(jobs)} sources, {failed} failed")
