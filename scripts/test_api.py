"""End-to-end test of a running install, through the gateway.

    sudo .venv/bin/python scripts/test_api.py      (sudo: reads the API key from .env)

Uses the GPU: the first request starts the OCR engine.
"""
import os
import sys
import tempfile
from pathlib import Path

import requests

from make_samples import scan_png, text_pdf

ROOT = Path(__file__).resolve().parent.parent


def env(name, default=""):
    value = os.getenv(name, "")
    if not value and (ROOT / ".env").exists():
        for line in (ROOT / ".env").read_text().splitlines():
            key, sep, val = line.partition("=")
            if sep and key.strip() == name:
                value = val.strip()
    return value or default


BASE = env("DATALAB_GATEWAY_URL", "http://127.0.0.1:8000").rstrip("/")
HEADERS = {"X-API-Key": env("DATALAB_API_KEY")}
failed = 0


def check(name, ok, detail=""):
    global failed
    print(("[PASS] " if ok else "[FAIL] ") + name + ("" if ok else f" - {detail}"))
    failed += not ok


def convert(path, headers=HEADERS, **data):
    with open(path, "rb") as f:
        return requests.post(f"{BASE}/marker/upload", headers=headers, data=data,
                             files={"file": (os.path.basename(path), f)}, timeout=1800)


with tempfile.TemporaryDirectory() as tmp:
    pdf, png = f"{tmp}/report.pdf", f"{tmp}/scan.png"
    text_pdf(pdf)
    scan_png(png)
    check("health", requests.get(f"{BASE}/health", timeout=30).json().get("marker") is True)
    check("refused without key", convert(pdf, headers={}).status_code == 401)
    r = requests.post(f"{BASE}/marker", headers=HEADERS, json={"filepath": "/etc/hostname"}, timeout=30)
    check("server file paths are not exposed", r.status_code == 404, r.status_code)
    for fmt in ("markdown", "json", "html", "chunks"):
        r = convert(pdf, output_format=fmt)
        check(f"text PDF -> {fmt}", r.status_code == 200 and r.json().get("format") == fmt, r.text[:200])
    r = convert(png)
    text = r.json().get("output", "") if r.status_code == 200 else r.text
    check("scanned image OCR", "Invoice" in text and "4,250" in text, text[:200])
    r = convert(pdf, force_ocr="true", paginate_output="true")
    check("force_ocr + paginate_output", r.status_code == 200 and "Quarterly" in r.json().get("output", ""), r.text[:200])

sys.exit(1 if failed else 0)
