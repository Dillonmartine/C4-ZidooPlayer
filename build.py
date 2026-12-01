#!/usr/bin/env python3
"""Generate driver.xml + icons, run tests, validate, and package dist/zidoo_movies.c4z."""
import os, re, subprocess, sys, zipfile
from lxml import etree

ROOT = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(ROOT, "src")
PKG = "zidoo_movies.c4z"

def check():
    problems = []
    xml_path = os.path.join(SRC, "driver.xml")
    tree = etree.parse(xml_path)
    text = open(xml_path, encoding="utf-8").read()
    for ns, rel in sorted(set(re.findall(r"controller://driver/([^/]+)/([^<\"]+)", text))):
        if ns != PKG[:-4]:
            problems.append(f"namespace {ns} != {PKG[:-4]}")
        if not os.path.exists(os.path.join(SRC, "www", rel)):
            problems.append(f"missing www/{rel}")
    for tag in ("small", "large"):
        if not os.path.exists(os.path.join(SRC, "www", tree.find(tag).text)):
            problems.append(f"missing {tag} icon")
    ok_types = {"STRING", "LIST", "RANGED_INTEGER", "RANGED_FLOAT", "DEVICE_SELECTOR", "LABEL", "SCROLL", "TRACK", "LINK", "DYNAMIC_LIST", "COLOR_SELECTOR", "CUSTOM_SELECT"}
    for pr in tree.findall("config/properties/property"):
        if pr.findtext("type") not in ok_types:
            problems.append(f"property {pr.findtext('name')}: unsupported type {pr.findtext('type')}")
    ids = [c.findtext("id") for c in tree.findall("connections/connection")]
    dup = {i for i in ids if ids.count(i) > 1}
    if dup:
        problems.append(f"duplicate connection ids {dup}")
    # every UI action/screen referenced exists
    screens = {s.findtext("Id") for s in tree.iter("Screen")}
    for sid in re.findall(r'"(\w+Screen)" }', open(os.path.join(SRC, "driver.lua"), encoding="utf-8").read()):
        if sid not in screens:
            problems.append("tab -> missing screen " + sid)
    lua = open(os.path.join(SRC, "driver.lua"), encoding="utf-8").read()
    for a in tree.iter("Action"):
        cmd = a.find("Command").findtext("Name")
        if f"function Navigator:{cmd}(" not in lua:
            problems.append("action without handler " + cmd)
    return problems

def main():
    subprocess.check_call([sys.executable, os.path.join(ROOT, "tools", "gen_xml.py")])
    subprocess.check_call([sys.executable, os.path.join(ROOT, "tools", "make_icons.py")])
    if "--no-test" not in sys.argv:
        subprocess.check_call([sys.executable, os.path.join(ROOT, "tests", "test_driver.py")])
    p = check()
    if p:
        print("\n".join(p)); sys.exit(1)
    os.makedirs(os.path.join(ROOT, "dist"), exist_ok=True)
    out = os.path.join(ROOT, "dist", PKG)
    if os.path.exists(out): os.remove(out)
    n = 0
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
        for base, dirs, files in os.walk(SRC):
            dirs.sort()
            for f in sorted(files):
                full = os.path.join(base, f)
                z.write(full, os.path.relpath(full, SRC).replace(os.sep, "/")); n += 1
    print(f"built dist/{PKG} ({n} files, {os.path.getsize(out)//1024} KB)")

if __name__ == "__main__":
    main()
