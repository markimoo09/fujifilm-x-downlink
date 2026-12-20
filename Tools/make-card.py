#!/usr/bin/env python3
"""Builds a big virtual card for vcam from a few real photos, so a test can stop or cut off a
transfer midway (19 photos go across in a few seconds even at camera Wi-Fi speed).

Usage: python3 -I Tools/make-card.py <source-folder> <out-folder> <count> [days] [ratings.json]

Photos from <source-folder> (searched recursively for .JPG/.RAF) are APFS-cloned (`cp -c`, no
extra disk) round-robin into <out-folder>/DCIM/100_FUJI as DSCF1000.JPG, DSCF1001.JPG, ...
Their modification times, which the vcam-fuji-xm5 image reports as the capture time, are spread
over the last [days] days (default 3), oldest first, the newest an hour ago. If [ratings.json]
maps source filenames to stars, <out-folder>/card-ratings.json gets the same for the new names.
"""
import json, os, subprocess, sys, time

src, out, count = sys.argv[1], sys.argv[2], int(sys.argv[3])
days = float(sys.argv[4]) if len(sys.argv) > 4 else 3
ratings = json.load(open(sys.argv[5])) if len(sys.argv) > 5 else {}

sources = sorted(os.path.join(d, f) for d, _, fs in os.walk(src) for f in fs
                 if f.upper().endswith((".JPG", ".RAF")) and not f.startswith("."))
if not sources:
    sys.exit("no photos in " + src)
dcim = os.path.join(out, "DCIM", "100_FUJI")
if os.path.exists(dcim) and os.listdir(dcim):
    sys.exit(dcim + " isn't empty")
os.makedirs(dcim, exist_ok=True)

newest = time.time() - 3600
span = days * 86400
out_ratings = {}
for i in range(count):
    s = sources[i % len(sources)]
    ext = os.path.splitext(s)[1].upper()
    name = "DSCF%04d%s" % (1000 + i, ext)
    dst = os.path.join(dcim, name)
    subprocess.run(["cp", "-c", s, dst], check=True)
    t = newest - span * (count - 1 - i) / max(count - 1, 1)
    os.utime(dst, (t, t))
    if os.path.basename(s) in ratings:
        out_ratings[name] = ratings[os.path.basename(s)]
if out_ratings:
    json.dump(out_ratings, open(os.path.join(out, "card-ratings.json"), "w"), indent=1, sort_keys=True)
print("%d photos in %s (from %d sources over %.1f days)" % (count, dcim, len(sources), days))
