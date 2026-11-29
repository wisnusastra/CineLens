#!/usr/bin/env python3
"""
CineLens Offline License Key Generator (for Lynk.id Crowdfunding & Sales)
-------------------------------------------------------------------------
Generates cryptographically signed offline license keys verifiable inside
CineLens iOS (lib/core/licensing/license_service.dart).

Format: CINE-<TIER>-<SER4>-<SIG1>-<SIG2> (20 Base32 chars total)
Tiers:
  FNDR = Founder Pass (Crowdfunding App Store, Lifetime PRO + Founder Badge)
  PROX = Pro License  (All 33 Film Stocks, ProRes, RAW, .cube LUT, Pro Editor)
  STUD = Studio Pass  (Creator / Agency Bundle)

Usage:
  python tools/generate_license_key.py                     # interactive mode
  python tools/generate_license_key.py --tier FNDR --count 100 --out keys.txt
  python tools/generate_license_key.py --verify CINE-FNDR-XXXX-XXXX-XXXX
"""

import argparse
import csv
import datetime
import secrets
from pathlib import Path

ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
SIGNING_SECRET = "CLNS_WSN135_APPSTORE_2026_V1"
VALID_TIERS = {"FNDR": "Founder Pass", "PROX": "Pro License", "STUD": "Studio Pass"}
LOG_CSV = Path(r"C:\Users\wisnu\Downloads\CineLens_Business_Kit\03_License_Keys_Generator\issued_keys_log.csv")


def compute_signature(tier_code: str, serial4: str) -> str:
    payload = f"{SIGNING_SECRET}|{tier_code}|{serial4}|CINELENS"
    h1 = 0x51A3C92D
    h2 = 0x7B4E10F5
    for rnd in range(6):
        for i, ch in enumerate(payload):
            c = ord(ch)
            h1 = ((h1 ^ (c + rnd * 31 + i * 17)) * 0x01000193) & 0xFFFFFFFF
            h1 = ((((h1 << 13) & 0xFFFFFFFF) | (h1 >> 19)) ^ (h2 >> 7)) & 0xFFFFFFFF
            h2 = ((h2 ^ (h1 + c * 13 + i * 29)) * 0x85EBCA6B) & 0xFFFFFFFF
            h2 = ((((h2 << 11) & 0xFFFFFFFF) | (h2 >> 21)) + 0x27D4EB2F) & 0xFFFFFFFF
        tmp = h1
        h1 = (h1 ^ (((h2 << 7) & 0xFFFFFFFF) | (h2 >> 25))) & 0xFFFFFFFF
        h2 = (h2 ^ (((tmp << 17) & 0xFFFFFFFF) | (tmp >> 15))) & 0xFFFFFFFF

    out = []
    for i in range(6):
        out.append(ALPHABET[(h1 >> (i * 5)) & 0x1F])
    top2 = (h1 >> 30) & 0x03
    low3 = h2 & 0x07
    out.append(ALPHABET[(top2 << 3) | low3])
    out.append(ALPHABET[(h2 >> 3) & 0x1F])
    return "".join(out)


def make_key(tier_code: str, serial4: str | None = None) -> str:
    tier_code = tier_code.upper()
    assert tier_code in VALID_TIERS, f"Invalid tier: {tier_code}"
    if serial4 is None:
        serial4 = "".join(secrets.choice(ALPHABET) for _ in range(4))
    else:
        serial4 = serial4.upper()
        assert len(serial4) == 4 and all(c in ALPHABET for c in serial4)
    sig = compute_signature(tier_code, serial4)
    return f"CINE-{tier_code}-{serial4}-{sig[:4]}-{sig[4:]}"


def verify_key(raw_key: str) -> str | None:
    clean = "".join(c for c in raw_key.upper() if c.isalnum())
    if len(clean) != 20 or not clean.startswith("CINE"):
        return None
    tier = clean[4:8]
    if tier not in VALID_TIERS:
        return None
    serial = clean[8:12]
    sig = clean[12:20]
    if not all(c in ALPHABET for c in serial):
        return None
    return tier if sig == compute_signature(tier, serial) else None


def log_keys(keys: list[str], tier: str, buyer: str = ""):
    LOG_CSV.parent.mkdir(parents=True, exist_ok=True)
    is_new = not LOG_CSV.exists()
    with LOG_CSV.open("a", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        if is_new:
            w.writerow(["timestamp", "tier", "license_key", "buyer_note"])
        now = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        for k in keys:
            w.writerow([now, tier, k, buyer])


def main():
    ap = argparse.ArgumentParser(description="CineLens License Key Generator")
    ap.add_argument("--tier", choices=["FNDR", "PROX", "STUD"], help="License tier")
    ap.add_argument("--count", type=int, default=1, help="Number of keys to generate")
    ap.add_argument("--serial", help="Optional fixed 4-char serial (Base32)")
    ap.add_argument("--buyer", default="", help="Optional buyer name/email note")
    ap.add_argument("--out", help="Optional output file path")
    ap.add_argument("--verify", help="Verify an existing license key")
    args = ap.parse_args()

    if args.verify:
        tier = verify_key(args.verify)
        if tier:
            print(f"[VALID] Tier: {tier} ({VALID_TIERS[tier]})")
        else:
            print("[INVALID] Key tidak valid atau rusak.")
        return

    if args.tier:
        seen = set()
        keys = []
        while len(keys) < args.count:
            k = make_key(args.tier, args.serial if args.count == 1 else None)
            if k not in seen:
                seen.add(k)
                keys.append(k)
        if args.out:
            Path(args.out).parent.mkdir(parents=True, exist_ok=True)
            Path(args.out).write_text("\n".join(keys) + "\n", encoding="utf-8")
            print(f"Generated {len(keys)} {args.tier} keys -> {args.out}")
        else:
            for k in keys:
                print(k)
        log_keys(keys, args.tier, args.buyer)
        return

    # Interactive mode (double-click .bat)
    print("==============================================")
    print("  CINELENS PRO - LICENSE KEY GENERATOR")
    print("  Store: https://lynk.id/wisnu135")
    print("==============================================")
    print("Pilih Tier:")
    print("  1. FNDR (Founder Pass - Crowdfunding App Store)")
    print("  2. PROX (Pro License)")
    print("  3. STUD (Studio / Creator Pass)")
    choice = input("Pilihan [1/2/3, default 1]: ").strip() or "1"
    tier = {"1": "FNDR", "2": "PROX", "3": "STUD"}.get(choice, "FNDR")
    count_str = input("Jumlah key yang mau dibuat [default 1]: ").strip() or "1"
    count = max(1, min(int(count_str), 500))
    buyer = input("Catatan pembeli / nama (opsional): ").strip()
    keys = [make_key(tier) for _ in range(count)]
    log_keys(keys, tier, buyer)
    print("\n--- LICENSE KEY SIAP KIRIM ---")
    for k in keys:
        print(f"  {k}")
    print(f"\nTercatat otomatis di: {LOG_CSV}")


if __name__ == "__main__":
    main()
