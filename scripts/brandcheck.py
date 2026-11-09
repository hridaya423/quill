import json
import re
import sys
from pathlib import Path

root = Path(__file__).resolve().parent.parent
site = root / "website"
mark = json.loads((root / "Sources/Quill/Brand/mark.json").read_text())
copy = json.loads((site / "src/data/brand.json").read_text())
theme = {
    name: (light, dark)
    for name, light, dark in re.findall(r"static let (\w+) = color\(0x([0-9A-F]{6}), 0x([0-9A-F]{6})\)", (root / "Sources/Quill/Theme.swift").read_text())
}
failures = []


def check(what, website, app):
    if website != app:
        failures.append(f"{what} differs from the app" if isinstance(app, str) and len(app) > 80 else f"{what}: website has {website}, app has {app}")


def numbers(path):
    return [float(v) for v in re.findall(r"-?\d+(?:\.\d+)?", path)]


def box(path, pad):
    v = numbers(path)
    xs, ys = v[0::2], v[1::2]
    x, y = min(xs) - pad, min(ys) - pad
    return [round(n, 4) for n in (x, y, max(xs) + pad - x, max(ys) + pad - y)]


def tight(path):
    xs, ys, at = [], [], None
    for op, args in re.findall(r"([MLCZ])([^MLCZ]*)", path):
        v = [float(n) for n in args.split()]
        if op in "ML":
            at = v
            xs.append(v[0])
            ys.append(v[1])
        elif op == "C":
            for axis, out in ((0, xs), (1, ys)):
                p0, p1, p2, p3 = at[axis], v[axis], v[axis + 2], v[axis + 4]
                a, b, c = -p0 + 3 * p1 - 3 * p2 + p3, 2 * (p0 - 2 * p1 + p2), p1 - p0
                roots = [-c / b] if a == 0 and b else []
                if a and b * b - 4 * a * c >= 0:
                    s = (b * b - 4 * a * c) ** 0.5
                    roots = [(-b + s) / (2 * a), (-b - s) / (2 * a)]
                for t in [1] + [t for t in roots if 0 < t < 1]:
                    u = 1 - t
                    out.append(u**3 * p0 + 3 * u * u * t * p1 + 3 * u * t * t * p2 + t**3 * p3)
            at = v[4:]
    return min(xs), min(ys), max(xs) - min(xs), max(ys) - min(ys)


def view(text):
    return [round(float(n), 4) for n in re.search(r'viewBox="([^"]+)"', text).group(1).split()]


for key in ["q", "uill", "wordmark"]:
    check(f"brand.json {key}", copy.get(key), mark[key])

favicon = (site / "public/favicon.svg").read_text()
check("favicon path", re.search(r'd="([^"]+)"', favicon).group(1), mark["path"])
check("favicon colours", re.findall(r"fill:#([0-9A-F]{6})", favicon), list(theme["accent"]))
check("favicon viewBox", view(favicon), view((root / "assets/brand/mark.svg").read_text()))

word = box(mark["wordmark"], 24)
check("wordmark viewBox", view((root / "assets/brand/wordmark.svg").read_text()), word)
check("Brand.astro viewBox", view((site / "src/components/Brand.astro").read_text()), word)
x, y, w, h = word
daylight = (site / "src/scripts/daylight.ts").read_text()
drawn = re.search(r"surface\.width / ([\d.]+), surface\.height / ([\d.]+)\);\s*ctx\.translate\(([\d.]+), ([\d.]+)\)", daylight).groups()
check("daylight.ts wordmark box", [float(n) for n in drawn], [w, h, -x, -y])
check("site.css wordmark aspect", re.search(r"aspect-ratio: ([\d.]+/[\d.]+);", (site / "src/styles/site.css").read_text()).group(1), f"{w:g}/{h:g}")

qx, qy, qw, qh = tight(mark["q"])
check("index.astro intro Q viewBox", view((site / "src/pages/index.astro").read_text()), [round(n, 4) for n in (qx, qy, qw, qh)])
used = re.search(r"\(442\.9 \+ ([\d.]+)\).*?\(561 \+ ([\d.]+)\)", daylight, re.S).groups()
used += (re.search(r"\* 1137\.2\) / ([\d.]+)", daylight).group(1),)
check("daylight.ts intro Q centre and height", [round(float(n), 3) for n in used], [round(n, 3) for n in (qx + qw / 2, qy + qh / 2, qh)])

css = dict(re.findall(r"--(\w+): #([0-9a-fA-F]{6});", (site / "src/styles/site.css").read_text()))
for token, name, side in [("cloud", "paper", 0), ("sky", "accent", 1), ("blue", "accent", 0), ("ink", "ink", 0), ("muted", "soft", 0), ("rule", "rule", 0)]:
    check(f"site.css --{token}", css.get(token, "").upper(), theme[name][side])
mjs = dict(re.findall(r"(\w+) = '#([0-9A-F]{6})'", (root / "assets/brand/brand.mjs").read_text()))
for token in ["cloud", "sky", "blue"]:
    check(f"brand.mjs {token}", css.get(token, "").upper(), mjs[token])

for failure in failures:
    print("FAIL:", failure)
print("brand check:", "failed" if failures else "website matches the app")
sys.exit(1 if failures else 0)
