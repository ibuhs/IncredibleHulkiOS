#!/usr/bin/env python3
"""Prints the compile flags a XeniOS build tree uses for one source. usage: flags.py <build dir> <target> <source name>"""
import os, shlex, subprocess, sys
build, target, name = sys.argv[1:4]
text = subprocess.run(["ninja", "-C", build, "-t", "commands", target], capture_output=True, text=True).stdout
for line in text.splitlines():
    args = shlex.split(line.split(" && ")[0])
    if " -c " in line and args[-1].endswith("/" + name):
        out, skip = [], 0
        for a in args[1:-1]:
            if skip: skip -= 1; continue
            if a in ("-MT", "-MF", "-o"): skip = 1; continue
            if a in ("-MD", "-c", "-g") or a.startswith("-flto"): continue
            out.append(a)
        # Xcode replaces its versioned SDK folders on update: use the installed SDK then.
        for i, a in enumerate(out[:-1]):
            if a == "-isysroot" and not os.path.isdir(out[i + 1]):
                platform = "iphoneos" if "iPhoneOS" in out[i + 1] else "macosx"
                out[i + 1] = subprocess.run(["xcrun", "--sdk", platform, "--show-sdk-path"],
                                            capture_output=True, text=True).stdout.strip()
        out = [shlex.quote(a) for a in out]
        print(" ".join(out)); break
