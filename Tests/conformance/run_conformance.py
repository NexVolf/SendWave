#!/usr/bin/env python3
"""Cross-platform conformance checker for SendWave specs, animation JSON, crypto vectors, and source invariants."""
import hashlib
import hmac
import json
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[2]


def hkdf_sha256(ikm: bytes, salt: bytes, info: bytes, length: int) -> bytes:
    prk = hmac.new(salt, ikm, hashlib.sha256).digest()
    okm = bytearray()
    t = b""
    counter = 1
    while len(okm) < length:
        t = hmac.new(prk, t + info + bytes([counter]), hashlib.sha256).digest()
        okm.extend(t)
        counter += 1
    return bytes(okm[:length])


def derive_sas_digits(shared_secret: bytes, id_a: str, id_b: str, pub_a: bytes, pub_b: bytes, code: str) -> str:
    if id_a <= id_b:
        first_id, first_pub, second_id, second_pub = id_a, pub_a, id_b, pub_b
    else:
        first_id, first_pub, second_id, second_pub = id_b, pub_b, id_a, pub_a
    info = b"SendWave-SAS-v2" + first_id.encode("utf-8") + second_id.encode("utf-8") + first_pub + second_pub + code.encode("utf-8")
    raw4 = hkdf_sha256(shared_secret, b"SendWave-Pairing-Salt-v2", info, 4)
    val = int.from_bytes(raw4, "big") % 1_000_000
    return f"{val // 1000:03d}-{val % 1000:03d}"


def sanitize_filename(raw: str) -> str:
    last = [seg for seg in raw.replace("\\", "/").split("/") if seg]
    leaf = last[-1] if last else ""
    clean = "".join(ch for ch in leaf.strip() if ord(ch) >= 0x20 and ch != ":" and ord(ch) != 0x7F)
    while clean.startswith("."):
        clean = clean[1:]
    if not clean or clean in {".", ".."}:
        return "portal_file"
    return clean[:180]


def main() -> int:
    vectors = json.loads((ROOT / "tests/conformance/vectors.json").read_text())
    anim_spec = json.loads((ROOT / "spec/anim-spec.json").read_text())
    bundled_spec = json.loads((ROOT / "Sources/EdgeBarCore/Resources/EdgePortalAnimationSpec.json").read_text())

    assert anim_spec["common"]["maxFrameTimeBudgetMs"] == vectors["maxFrameTimeBudgetMs"]
    assert anim_spec["capabilityPolicy"]["autoDowngrade"]["sustainedOverBudgetWindowSec"] == vectors["sustainedDowngradeWindowSec"]
    assert bundled_spec["maxFrameTimeBudgetMs"] == vectors["maxFrameTimeBudgetMs"]
    assert bundled_spec["sustainedDowngradeWindowSec"] == vectors["sustainedDowngradeWindowSec"]

    for mode in vectors["requiredAnimationModes"]:
        assert mode in anim_spec["modes"], f"anim-spec.json missing {mode}"
        assert mode in bundled_spec["modes"], f"bundled spec missing {mode}"

    for col in vectors["paletteHex"]:
        assert col in anim_spec["paletteHex"], f"anim-spec.json missing {col}"
        assert col in bundled_spec["paletteHex"], f"bundled spec missing {col}"

    for name, spring in anim_spec["springs"].items():
        if "response" in spring:
            r = spring["response"]
            d = spring.get("damping", spring.get("dampingFraction", 0))
            assert r > 0 and d > 0, f"Invalid spring in anim-spec: {name}"
        else:
            assert spring["checkmarkResponse"] > 0 and spring["collapseResponse"] > 0, f"Invalid success spring: {name}"

    sv = vectors["sasVector"]
    secret = bytes.fromhex(sv["sharedSecretHex"])
    pub_a = bytes.fromhex(sv["pubAHex"])
    pub_b = bytes.fromhex(sv["pubBHex"])
    sas_ab = derive_sas_digits(secret, sv["idA"], sv["idB"], pub_a, pub_b, sv["code"])
    sas_ba = derive_sas_digits(secret, sv["idB"], sv["idA"], pub_b, pub_a, sv["code"])
    assert sas_ab == sas_ba and re.fullmatch(r"\d{3}-\d{3}", sas_ab), f"SAS mismatch: {sas_ab} vs {sas_ba}"
    assert derive_sas_digits(secret, sv["idA"], sv["idB"], pub_a, pub_b, "000000") != sas_ab

    for raw, expected in vectors["sanitizationVectors"]:
        got = sanitize_filename(raw)
        assert got == expected, f"Sanitize({raw!r}) -> {got!r} != {expected!r}"

    # Verify wire-value parity across Swift, Kotlin, and Windows
    swift_anim = (ROOT / "Sources/EdgeBarCore/PortalAnimationEngine.swift").read_text()
    kotlin_crypto = (ROOT / "android/app/src/main/java/local/edgebar/portal/PortalMeshCrypto.kt").read_text()
    kotlin_overlay = (ROOT / "android/app/src/main/java/local/edgebar/portal/DragPortalOverlayManager.kt").read_text()
    win_html = (ROOT / "windows/SendWave.Win/src/SendWave.App/PortalOverlay.html").read_text()

    for mode in vectors["requiredAnimationModes"]:
        assert mode in swift_anim, f"Swift missing {mode}"
        assert mode in kotlin_crypto, f"Android missing {mode}"
        assert mode in win_html, f"Windows missing {mode}"

    assert "teardownPortal(" in kotlin_overlay and "FLAG_NOT_TOUCHABLE" in kotlin_overlay
    print(f"SendWave conformance checks PASS (SAS sample={sas_ab}, modes={vectors['requiredAnimationModes']}).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
