#!/usr/bin/env python3
"""
CineLens Commercial 33x33x33 .cube 3D LUT Pack Exporter
-----------------------------------------------------
Parses all 34 authentic FilmEngine stocks directly from ios/Runner/AppDelegate.swift
and executes the exact Swift color science (linear dye crosstalk, per-channel S-curve,
highlight/shadow desaturation, shadow/highlight tints, 3D hue compression + skin recovery,
and black/white print point) to export studio-grade 33x33x33 .cube files compatible with:
  - CapCut (iOS / Android / Desktop)
  - VN Video Editor
  - Blackmagic Camera (iOS / Android)
  - Adobe Premiere Pro & Lightroom
  - DaVinci Resolve & Final Cut Pro
  - CineLens iOS
"""

import math
import os
import re
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APP_DELEGATE = ROOT / "ios" / "Runner" / "AppDelegate.swift"
OUT_ROOT = Path(r"C:\Users\wisnu\Downloads\CineLens_Business_Kit")
LUT_DIR = OUT_ROOT / "01_CineLens_Master_LUT_Pack" / "CineLens_33_Film_LUTs"

STOCK_META = {
    # 01_Hollywood_Cinema
    "arri_alexa_709":         ("01_Hollywood_Cinema", "01_ARRI_Alexa_709",           "ARRI Alexa 709"),
    "kodak_2383":             ("01_Hollywood_Cinema", "02_Kodak_2383_Print",         "Kodak 2383 Print"),
    "kodak_vision3_250d":     ("01_Hollywood_Cinema", "03_Kodak_Vision3_250D",       "Kodak Vision3 250D"),
    "teal_orange":            ("01_Hollywood_Cinema", "04_Orange_And_Teal_Cinema",   "Orange & Teal Cinema"),
    "eterna_vivid_500_2383":  ("01_Hollywood_Cinema", "05_Eterna_Vivid_500_2383",    "Eterna Vivid 500 +2383"),
    "eterna_vivid_500_3513":  ("01_Hollywood_Cinema", "06_Eterna_Vivid_500_3513",    "Eterna Vivid 500 +3513"),
    "eterna_vivid_500d_2383": ("01_Hollywood_Cinema", "07_Eterna_Vivid_500D_2383",   "Eterna Vivid 500D +2383"),
    "eterna_vivid_500d_3513": ("01_Hollywood_Cinema", "08_Eterna_Vivid_500D_3513",   "Eterna Vivid 500D +3513"),
    "cinelens_flat":          ("01_Hollywood_Cinema", "09_CineLens_Flat_Log",        "CineLens Flat Profile"),
    # 02_Night_Urban_Cool
    "metro_teal":             ("02_Night_Urban_Cool", "01_Metro_Teal_Night",         "Metro Teal Night"),
    "nocturne_200t":          ("02_Night_Urban_Cool", "07_Nocturne_200T_Rain",       "Nocturne 200T Rain"),
    "rooftop_cyan":           ("02_Night_Urban_Cool", "02_Blue_Hour_Rooftop",        "Blue Hour Rooftop"),
    "tokyo_petrol":           ("02_Night_Urban_Cool", "03_Tokyo_Petrol_500T",        "Tokyo Petrol 500T"),
    "cinestill_800t":         ("02_Night_Urban_Cool", "04_CineStill_800T_Night",     "CineStill 800T"),
    "nordic_ice":             ("02_Night_Urban_Cool", "05_Nordic_Slate_Ice",         "Nordic Slate"),
    "cool_chrome":            ("02_Night_Urban_Cool", "06_Cool_Chrome_100",          "Cool Chrome 100"),
    # 03_Film_35mm_Classic
    "kodak_portra_400":       ("03_Film_35mm_Classic", "01_Kodak_Portra_400",        "Kodak Portra 400"),
    "kodak_gold_200":         ("03_Film_35mm_Classic", "02_Kodak_Gold_200",          "Kodak Gold 200"),
    "kodak_ektar_100":        ("03_Film_35mm_Classic", "03_Kodak_Ektar_100",         "Kodak Ektar 100"),
    "fuji_pro_400h":          ("03_Film_35mm_Classic", "04_Fuji_Pro_400H",           "Fuji Pro 400H"),
    "fuji_superia_400":       ("03_Film_35mm_Classic", "05_Fuji_Superia_400",        "Fuji Superia 400"),
    "c200_endura":            ("03_Film_35mm_Classic", "06_Fujicolor_C200_Endura",   "Fujicolor C200 +Endura"),
    "cinestill_50d":          ("03_Film_35mm_Classic", "07_CineStill_50D_Daylight",  "CineStill 50D"),
    "vintage_16mm":           ("03_Film_35mm_Classic", "08_Vintage_16mm_Analog",     "Vintage 16mm"),
    # 04_Slide_Vibrant_Warm
    "fuji_velvia":            ("04_Slide_Vibrant_Warm", "01_Fuji_Velvia_Vivid",      "Fuji Velvia"),
    "velvia_50_2383":         ("04_Slide_Vibrant_Warm", "02_Velvia_50_2383",         "Velvia 50 +2383"),
    "provia_100f":            ("04_Slide_Vibrant_Warm", "03_Provia_100F_Slide",      "Provia 100F"),
    "agfa_xrs_200":           ("04_Slide_Vibrant_Warm", "04_Agfacolor_XRS_200",      "Agfacolor XRS 200"),
    "agfa_rsx_ii_200":        ("04_Slide_Vibrant_Warm", "05_Agfa_Chrome_RSX_II",     "Agfa Chrome RSX II"),
    "golden_hour":            ("04_Slide_Vibrant_Warm", "06_Golden_Hour_Sunset",     "Golden Hour"),
    # 05_Monochrome_Editorial
    "leica_chiaroscuro":      ("05_Monochrome_Editorial", "01_Leica_Chiaroscuro",    "Leica Chiaroscuro"),
    "kodak_trix_400":         ("05_Monochrome_Editorial", "02_Kodak_TriX_400_BW",    "Kodak Tri-X 400"),
    "ilford_hp5":             ("05_Monochrome_Editorial", "03_Ilford_HP5_Plus_BW",   "Ilford HP5 Plus"),
    "noir_bw":                ("05_Monochrome_Editorial", "04_Noir_35mm_BW",         "Noir B&W"),
}


def srgb_to_linear(c: float) -> float:
    v = max(c, 0.0)
    return v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4


def linear_to_srgb(l: float) -> float:
    v = max(l, 0.0)
    return v * 12.92 if v <= 0.0031308 else 1.055 * (v ** (1.0 / 2.4)) - 0.055


def smoothstep(a: float, b: float, x: float) -> float:
    t = min(max((x - a) / (b - a), 0.0), 1.0)
    return t * t * (3.0 - 2.0 * t)


def s_curve(v: float, k: float, pivot: float) -> float:
    l0 = 1.0 / (1.0 + math.exp(-k * (0.0 - pivot)))
    l1 = 1.0 / (1.0 + math.exp(-k * (1.0 - pivot)))
    lv = 1.0 / (1.0 + math.exp(-k * (v - pivot)))
    return (lv - l0) / (l1 - l0)


def rgb_to_hsv(r: float, g: float, b: float):
    max_c = max(r, g, b)
    min_c = min(r, g, b)
    delta = max_c - min_c
    v = max_c
    s = (delta / max_c) if max_c > 1e-6 else 0.0
    h = 0.0
    if delta > 1e-6:
        if max_c == r:
            h = 60.0 * math.fmod((g - b) / delta, 6.0)
        elif max_c == g:
            h = 60.0 * (((b - r) / delta) + 2.0)
        else:
            h = 60.0 * (((r - g) / delta) + 4.0)
        if h < 0.0:
            h += 360.0
    return h, s, v


def hsv_to_rgb(h: float, s: float, v: float):
    hh = math.fmod(h, 360.0)
    if hh < 0.0:
        hh += 360.0
    c = v * s
    x = c * (1.0 - abs(math.fmod(hh / 60.0, 2.0) - 1.0))
    m = v - c
    if hh < 60.0:
        r1, g1, b1 = c, x, 0.0
    elif hh < 120.0:
        r1, g1, b1 = x, c, 0.0
    elif hh < 180.0:
        r1, g1, b1 = 0.0, c, x
    elif hh < 240.0:
        r1, g1, b1 = 0.0, x, c
    elif hh < 300.0:
        r1, g1, b1 = x, 0.0, c
    else:
        r1, g1, b1 = c, 0.0, x
    return r1 + m, g1 + m, b1 + m


def shortest_hue_delta(h: float, target: float) -> float:
    d = math.fmod(target - h, 360.0)
    if d > 180.0:
        d -= 360.0
    if d < -180.0:
        d += 360.0
    return d


def hue_bell(h: float, center: float, half_width: float) -> float:
    dist = abs(shortest_hue_delta(h, center))
    if dist >= half_width:
        return 0.0
    t = 1.0 - (dist / half_width)
    return t * t * (3.0 - 2.0 * t)


def apply_hue_profile(r, g, b, orig_r, orig_g, orig_b, luma, profile):
    h0, s0, v0 = rgb_to_hsv(orig_r, orig_g, orig_b)
    skin_orig = (
        hue_bell(h0, 21.0, 22.0)
        * smoothstep(0.10, 0.25, s0)
        * smoothstep(0.14, 0.32, v0)
        * (1.0 - smoothstep(0.84, 0.96, v0))
    )
    warm_light_orig = (
        hue_bell(h0, 28.0, 32.0)
        * smoothstep(0.76, 0.94, v0)
        * smoothstep(0.28, 0.55, s0)
    )
    h, s, v = rgb_to_hsv(r, g, b)
    chroma_mask = smoothstep(0.04, 0.20, s)
    hl_mask = smoothstep(0.50, 0.92, luma)
    skin_keep = 0.0

    if profile == "teal_orange":
        orig_chroma = smoothstep(0.07, 0.26, s0)
        sh_mask = 1.0 - smoothstep(0.08, 0.45, luma)
        hl_mask_ot = smoothstep(0.60, 0.95, luma)
        cool_zone = hue_bell(h0, 206.0, 82.0) * orig_chroma
        green_zone = hue_bell(h0, 96.0, 56.0) * orig_chroma * (1.0 - warm_light_orig) * (1.0 - 0.85 * skin_orig)
        warm_accent = hue_bell(h0, 24.0, 32.0) * orig_chroma * (1.0 - 0.72 * skin_orig)
        cool_target = 186.0 + 10.0 * sh_mask
        warm_target = 23.0 * sh_mask + (27.0 + 8.0 * hl_mask_ot) * (1.0 - sh_mask)
        h += shortest_hue_delta(h, cool_target) * 0.72 * cool_zone
        h += shortest_hue_delta(h, 150.0) * 0.62 * green_zone
        h += shortest_hue_delta(h, warm_target) * (0.62 * warm_accent + 0.52 * warm_light_orig)
        s = min(max(s * (1.0 + 0.20 * cool_zone + 0.26 * (warm_accent + warm_light_orig) - 0.44 * green_zone), 0.0), 1.0)
        v = min(max(v * (1.0 - 0.06 * cool_zone - 0.22 * green_zone - 0.04 * warm_accent), 0.0), 1.0)
        skin_keep = 0.68
    elif profile == "metro_teal":
        cool_zone = hue_bell(h, 195.0, 108.0)
        h += shortest_hue_delta(h, 186.0) * 0.72 * cool_zone * chroma_mask
        h += shortest_hue_delta(h, 20.0 + 14.0 * hl_mask) * 0.52 * warm_light_orig * chroma_mask
        s = min(max(s * (1.0 + 0.30 * cool_zone + 0.34 * warm_light_orig), 0.0), 1.0)
        skin_keep = 0.58
    elif profile == "rooftop_cyan":
        cool_zone = hue_bell(h, 200.0, 105.0)
        h += shortest_hue_delta(h, 198.0) * 0.65 * cool_zone * chroma_mask
        h += shortest_hue_delta(h, 34.0) * 0.45 * warm_light_orig * chroma_mask
        s = min(max(s * (1.0 + 0.28 * cool_zone + 0.24 * warm_light_orig), 0.0), 1.0)
        skin_keep = 0.74
    elif profile == "nordic_ice":
        blue_zone = hue_bell(h, 215.0, 88.0)
        green_zone = hue_bell(h, 115.0, 60.0)
        warm_zone = hue_bell(h, 40.0, 48.0) * (1.0 - 0.75 * skin_orig)
        h += shortest_hue_delta(h, 214.0) * 0.60 * blue_zone * chroma_mask
        h += shortest_hue_delta(h, 188.0) * 0.50 * green_zone * chroma_mask
        s = min(max(s * (1.0 + 0.16 * blue_zone - 0.48 * green_zone - 0.40 * warm_zone), 0.0), 1.0)
        skin_keep = 0.56
    elif profile == "tokyo_petrol":
        cool_zone = hue_bell(h, 172.0, 96.0)
        red_zone = hue_bell(h, 355.0, 26.0) * (1.0 - 0.70 * skin_orig)
        yellow_zone = hue_bell(h, 56.0, 32.0) * (1.0 - 0.70 * skin_orig)
        h += shortest_hue_delta(h, 168.0) * 0.72 * cool_zone * chroma_mask
        h += shortest_hue_delta(h, 145.0) * 0.30 * yellow_zone * chroma_mask
        s = min(max(s * (1.0 + 0.28 * cool_zone + 0.35 * red_zone - 0.22 * yellow_zone), 0.0), 1.0)
        skin_keep = 0.58
    elif profile == "cool_chrome":
        blue_zone = hue_bell(h, 212.0, 72.0)
        yellow_zone = hue_bell(h, 52.0, 34.0) * (1.0 - 0.80 * skin_orig)
        h += shortest_hue_delta(h, 208.0) * 0.42 * blue_zone * chroma_mask
        s = min(max(s * (1.0 + 0.24 * blue_zone - 0.32 * yellow_zone), 0.0), 1.0)
        skin_keep = 0.68
    elif profile == "nocturne_200t":
        orig_chroma = smoothstep(0.14, 0.38, s0)
        cool_pull = hue_bell(h, 204.0, 95.0) * smoothstep(0.06, 0.28, s)
        green_orig = hue_bell(h0, 95.0, 48.0) * orig_chroma * (1.0 - warm_light_orig)
        h += shortest_hue_delta(h, 201.0) * 0.45 * cool_pull
        h += shortest_hue_delta(h, 197.0) * 0.62 * green_orig
        s = min(max(s * (1.0 - 0.36 * green_orig + 0.13 * cool_pull), 0.0), 1.0)
        v = min(max(v * (1.0 - 0.28 * green_orig), 0.0), 1.0)
        if warm_light_orig > 0.001:
            h += shortest_hue_delta(h, 38.0) * 0.78 * warm_light_orig
            s = min(max(s * (1.0 + 0.20 * warm_light_orig), 0.0), 1.0)
            v = min(max(v + 0.22 * warm_light_orig, 0.0), 1.0)
        skin_keep = 0.54

    nr, ng, nb = hsv_to_rgb(h, s, v)

    if profile == "teal_orange":
        warm_protect = hue_bell(h0, 28.0, 34.0) * smoothstep(0.12, 0.36, s0)
        teal_mid_w = (
            smoothstep(0.05, 0.16, luma)
            * (1.0 - smoothstep(0.45, 0.74, luma))
            * (1.0 - 0.85 * warm_protect)
            * (1.0 - 0.70 * skin_orig)
            * 0.30
        )
        nr = nr * (1.0 - teal_mid_w) + (nr * 0.62) * teal_mid_w
        ng = ng * (1.0 - teal_mid_w) + (ng * 1.04) * teal_mid_w
        nb = nb * (1.0 - teal_mid_w) + (nb * 1.18) * teal_mid_w
        cream_w = smoothstep(0.68, 1.0, luma)
        nr = nr * (1.0 - 0.01 * cream_w) + 0.022 * cream_w
        ng = ng * (1.0 - 0.03 * cream_w) + 0.008 * cream_w
        nb = nb * (1.0 - 0.12 * cream_w) - 0.018 * cream_w

    if profile == "nocturne_200t":
        orig_luma = 0.2126 * orig_r + 0.7152 * orig_g + 0.0722 * orig_b
        peak_core = smoothstep(0.78, 0.99, orig_luma)
        if peak_core > 0.001:
            pw = peak_core * 0.82
            nr = nr * (1.0 - pw) + 0.965 * pw
            ng = ng * (1.0 - pw) + 0.905 * pw
            nb = nb * (1.0 - pw) + 0.785 * pw

    if skin_keep > 0.0 and skin_orig > 0.001:
        sk_r0 = min(max(s_curve(orig_r * 0.98, 5.5, 0.51), 0.0), 1.0)
        sk_g0 = min(max(s_curve(orig_g * 1.00, 5.5, 0.51), 0.0), 1.0)
        sk_b0 = min(max(s_curve(orig_b * 1.04, 5.5, 0.51), 0.0), 1.0)
        sh_h, sh_s, sh_v = rgb_to_hsv(sk_r0, sk_g0, sk_b0)
        if sh_s > 0.30:
            sh_s = 0.30 + (sh_s - 0.30) * 0.52
        if profile == "rooftop_cyan":
            sh_v = min(sh_v * 1.04, 1.0)
            sh_s *= 0.86
        sk_r, sk_g, sk_b = hsv_to_rgb(sh_h, sh_s, sh_v)
        w = skin_orig * skin_keep
        nr = nr * (1.0 - w) + sk_r * w
        ng = ng * (1.0 - w) + sk_g * w
        nb = nb * (1.0 - w) + sk_b * w

    return min(max(nr, 0.0), 1.0), min(max(ng, 0.0), 1.0), min(max(nb, 0.0), 1.0)


def film_color(r: float, g: float, b: float, p: dict):
    lr = srgb_to_linear(r)
    lg = srgb_to_linear(g)
    lb = srgb_to_linear(b)

    if p["mono"] is not None:
        m = p["mono"]
        y = m[0] * lr + m[1] * lg + m[2] * lb
        lr = lg = lb = y
    else:
        m = p["mix"]
        nr = m[0] * lr + m[1] * lg + m[2] * lb
        ng = m[3] * lr + m[4] * lg + m[5] * lb
        nb = m[6] * lr + m[7] * lg + m[8] * lb
        lr, lg, lb = nr, ng, nb

    gain = 2.0 ** p["ev"]
    er = linear_to_srgb(min(max(lr * gain, 0.0), 4.0))
    eg = linear_to_srgb(min(max(lg * gain, 0.0), 4.0))
    eb = linear_to_srgb(min(max(lb * gain, 0.0), 4.0))

    out_r = s_curve(er, p["k"][0], p["pivot"][0])
    out_g = s_curve(eg, p["k"][1], p["pivot"][1])
    out_b = s_curve(eb, p["k"][2], p["pivot"][2])

    luma = 0.2126 * out_r + 0.7152 * out_g + 0.0722 * out_b
    sat = (
        p["sat"]
        * (1.0 - p["hlDesat"] * smoothstep(0.55, 1.0, luma))
        * (1.0 - p["shDesat"] * (1.0 - smoothstep(0.0, 0.25, luma)))
    )
    out_r = luma + (out_r - luma) * sat
    out_g = luma + (out_g - luma) * sat
    out_b = luma + (out_b - luma) * sat

    sw = (1.0 - luma) * (1.0 - luma)
    hw = luma * luma
    def apply_tint(val, st, ht):
        s_delta = st * sw * (min(max(val, 0.0) / 0.12, 1.0) if st < 0.0 else 1.0)
        return val + s_delta + ht * hw
    out_r = apply_tint(out_r, p["shadowTint"][0], p["hlTint"][0])
    out_g = apply_tint(out_g, p["shadowTint"][1], p["hlTint"][1])
    out_b = apply_tint(out_b, p["shadowTint"][2], p["hlTint"][2])

    if p["hueProfile"] is not None:
        out_r, out_g, out_b = apply_hue_profile(
            min(max(out_r, 0.0), 1.0),
            min(max(out_g, 0.0), 1.0),
            min(max(out_b, 0.0), 1.0),
            r, g, b, luma, p["hueProfile"],
        )

    span = p["white"] - p["black"]
    fr = min(max(p["black"] + out_r * span, 0.0), 1.0)
    fg = min(max(p["black"] + out_g * span, 0.0), 1.0)
    fb = min(max(p["black"] + out_b * span, 0.0), 1.0)
    return fr, fg, fb


def parse_swift_stocks() -> dict:
    src = APP_DELEGATE.read_text(encoding="utf-8")
    start = src.index("private static let stocks: [String: FilmStockParams] = [")
    end = src.index("\n  ]", start) + 4
    block = src[start:end]

    stocks = {}
    entry_re = re.compile(r'"([a-z0-9_]+)"\s*:\s*FilmStockParams\(([\s\S]*?)\)\s*,?', re.M)
    for m in entry_re.finditer(block):
        sid = m.group(1)
        body = m.group(2)

        def get_list(name):
            lm = re.search(rf'\b{name}\s*:\s*(\[[^\]]+\]|nil)', body)
            if not lm or lm.group(1) == "nil":
                return None
            return [float(x.strip()) for x in lm.group(1).strip("[]").split(",") if x.strip()]

        def get_num(name):
            nm = re.search(rf'\b{name}\s*:\s*([-+]?[0-9]*\.?[0-9]+)', body)
            return float(nm.group(1)) if nm else 0.0

        def get_str(name):
            sm = re.search(rf'\b{name}\s*:\s*"([^"]+)"', body)
            return sm.group(1) if sm else None

        stocks[sid] = {
            "mix": get_list("mix"),
            "ev": get_num("ev"),
            "k": get_list("k"),
            "pivot": get_list("pivot"),
            "sat": get_num("sat"),
            "hlDesat": get_num("hlDesat"),
            "shDesat": get_num("shDesat"),
            "shadowTint": get_list("shadowTint"),
            "hlTint": get_list("hlTint"),
            "black": get_num("black"),
            "white": get_num("white"),
            "mono": get_list("mono"),
            "hueProfile": get_str("hueProfile"),
        }
    return stocks


def write_cube(path: Path, title: str, params: dict, size: int = 33):
    path.parent.mkdir(parents=True, exist_ok=True)
    last = float(size - 1)
    lines = [
        "# Created by CineLens PRO (https://lynk.id/wisnu135)",
        f'TITLE "{title}"',
        "DOMAIN_MIN 0.0 0.0 0.0",
        "DOMAIN_MAX 1.0 1.0 1.0",
        f"LUT_3D_SIZE {size}",
        "",
    ]
    for bi in range(size):
        b = bi / last
        for gi in range(size):
            g = gi / last
            for ri in range(size):
                r = ri / last
                fr, fg, fb = film_color(r, g, b, params)
                lines.append(f"{fr:.6f} {fg:.6f} {fb:.6f}")
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def main():
    stocks = parse_swift_stocks()
    print(f"Parsed {len(stocks)} authentic CineLens stocks from AppDelegate.swift")
    assert len(stocks) >= 34, f"Expected >= 34 stocks, got {len(stocks)}"

    exported = []
    for sid, params in stocks.items():
        folder, fname, title = STOCK_META.get(sid, ("06_Bonus", sid, sid.replace("_", " ").title()))
        out_path = LUT_DIR / folder / f"CineLens_{fname}.cube"
        write_cube(out_path, f"CineLens {title}", params, size=33)
        exported.append(out_path)
        print(f"  [OK] {folder}/{out_path.name}")

    # Write buyer installation guide inside the LUT Pack folder
    guide_path = LUT_DIR / "BACA_DULU_Panduan_Install_LUT.txt"
    guide_path.write_text(
        """============================================================
  CINELENS MASTER FILM LUT PACK (33x33x33 .CUBE 3D LUTs)
  Official Store: https://lynk.id/wisnu135
============================================================

Terima kasih sudah mendukung CineLens!
Paket ini berisi 34 file .cube 3D LUT resolusi studio (33x33x33)
yang dirender langsung dari mesin color science CineLens PRO.

Kompatibel 100% dengan:
- CapCut (iOS / Android / PC / Mac)
- VN Video Editor (iOS / Android)
- Blackmagic Camera (iOS / Android)
- DaVinci Resolve / Adobe Premiere Pro / Final Cut Pro
- Adobe Lightroom & Photoshop
- CineLens iOS

------------------------------------------------------------
CARA INSTALL SINGKAT
------------------------------------------------------------
1. CAPCUT (HP / PC):
   - Buka proyek -> klik Adjust / Penyesuaian -> pilih "LUT"
   - Klik "+ Import" -> pilih file .cube dari folder ini.
   - Tip: Atur intensitas di 60%-85% untuk hasil paling natural!

2. VN VIDEO EDITOR (HP):
   - Extract file ZIP ini di Files / File Manager.
   - Buka VN -> pilih menu "Filter" -> klik "+" -> "Import from Files".
   - Pilih folder LUT yang diinginkan.

3. BLACKMAGIC CAMERA (iOS / Android):
   - Buka Settings -> LUTs -> Import LUT -> pilih file .cube.
   - Aktifkan "Display LUT" atau "Record LUT to Clip".

4. PREMIERE PRO / DAVINCI RESOLVE:
   - Premiere: Lumetri Color -> Creative -> Look -> Browse -> pilih .cube.
   - DaVinci: Project Settings -> Color Management -> Open LUT Folder -> copy folder ini -> Update Lists.

5. CINELENS iOS:
   - Buka drawer M -> Tab LOOK -> klik "IMPORT .CUBE" -> pilih file .cube.

------------------------------------------------------------
LISENSI PENGGUNAAN
------------------------------------------------------------
- Bebas dipakai untuk proyek pribadi maupun komersial (klien, YouTube,
  TikTok, Reels, Wedding, Iklan).
- Dilarang menjual ulang atau membagikan file mentah .cube ini ke publik.

Butuh bantuan atau update terbaru?
Kunjungi: https://lynk.id/wisnu135
Email: wisnusastra9@gmail.com
""",
        encoding="utf-8",
    )

    # Zip the LUT Pack ready for 1-click upload to Lynk.id!
    zip_path = OUT_ROOT / "01_CineLens_Master_LUT_Pack" / "CineLens_33_Master_Film_LUT_Pack.zip"
    with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for file_path in sorted(LUT_DIR.rglob("*")):
            if file_path.is_file():
                zf.write(file_path, file_path.relative_to(LUT_DIR.parent))

    print(f"\nExported {len(exported)} .cube LUTs!")
    print(f"ZIP ready for Lynk.id: {zip_path} ({zip_path.stat().st_size / (1024*1024):.2f} MB)")


if __name__ == "__main__":
    main()
