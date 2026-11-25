"""Datalab Marker OCR - API endpoint test suite.

Tests all public endpoints of the local marker_server and prints a summary.
Usage:
    /nvme0n1-disk/nvme01/datalab-OCR/.venv/bin/python scripts/test_api.py
"""
import json
import sys
import urllib.request
import urllib.error

BASE = "http://localhost:8000"
SAMPLE = str(__import__("pathlib").Path(__file__).resolve().parent.parent / "data/samples/switch_transformers.pdf")
SAMPLE2 = str(__import__("pathlib").Path(__file__).resolve().parent.parent / "data/samples/thinkpython.pdf")

results = []


def check(name, cond, detail=""):
    results.append((name, bool(cond), detail))
    print(f"[{'PASS' if cond else 'FAIL'}] {name}" + (f" - {detail}" if detail and not cond else ""))


def http(method, url, data=None, headers=None, timeout=900):
    req = urllib.request.Request(url, method=method, data=data, headers=headers or {})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


def main():
    print("== Datalab Marker OCR API tests ==")
    s, b = http("GET", f"{BASE}/")
    check("GET / returns index HTML", s == 200 and b"Marker API" in b, f"status={s}")

    s, b = http("GET", f"{BASE}/docs")
    check("GET /docs serves Swagger UI", s == 200 and b"swagger" in b.lower(), f"status={s}")

    s, b = http("GET", f"{BASE}/openapi.json")
    paths = json.loads(b).get("paths", {}).keys() if s == 200 else []
    check("OpenAPI exposes /marker and /marker/upload",
          "/marker" in paths and "/marker/upload" in paths, f"paths={list(paths)}")

    def post_marker(payload):
        return http("POST", f"{BASE}/marker",
                    data=json.dumps(payload).encode(),
                    headers={"Content-Type": "application/json"})

    for fmt in ["markdown", "json", "html", "chunks"]:
        s, b = post_marker({"filepath": SAMPLE, "page_range": "0", "output_format": fmt})
        try:
            d = json.loads(b)
            ok = d.get("success") is True and d.get("format") == fmt
        except Exception:
            ok = False
        check(f"POST /marker output_format={fmt}", ok, f"status={s}, body={b[:120]!r}")

    s, b = post_marker({"filepath": SAMPLE2, "page_range": "0,1", "force_ocr": True,
                        "paginate_output": True, "output_format": "markdown"})
    try:
        d = json.loads(b)
        ok = d.get("success") is True and "----" in d.get("output", "")
    except Exception:
        ok = False
    check("POST /marker force_ocr + paginate_output", ok, f"status={s}")

    s, b = post_marker({"filepath": SAMPLE, "page_range": "0", "output_format": "json",
                        "mode": "balanced"})
    try:
        ok = json.loads(b).get("success") is True
    except Exception:
        ok = False
    check("POST /marker mode=balanced (json)", ok, f"status={s}")

    # multipart upload
    boundary = "----markertest"
    fields = [f"--{boundary}\r\nContent-Disposition: form-data; name=\"{field}\"\r\n\r\n{value}\r\n"
              for field, value in [("output_format", "markdown"), ("page_range", "0")]]
    with open(SAMPLE2, "rb") as f:
        file_bytes = f.read()
    file_part = (f"--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"thinkpython.pdf\"\r\n"
                 f"Content-Type: application/pdf\r\n\r\n").encode() + file_bytes + b"\r\n"
    body = "".join(fields).encode() + file_part + f"--{boundary}--\r\n".encode()
    s, b = http("POST", f"{BASE}/marker/upload", data=body,
                headers={"Content-Type": f"multipart/form-data; boundary={boundary}"})
    try:
        ok = json.loads(b).get("success") is True
    except Exception:
        ok = False
    check("POST /marker/upload multipart PDF", ok, f"status={s}, body={b[:120]!r}")

    # error handling
    s, b = post_marker({"filepath": "/nonexistent/x.pdf"})
    try:
        ok = json.loads(b).get("success") is False
    except Exception:
        ok = False
    check("POST /marker missing file returns success=false", ok, f"status={s}")

    # GUI
    s, b = http("GET", "http://localhost:8501/", timeout=60)
    check("WebUI (streamlit) reachable on :8501", s == 200, f"status={s}")

    passed = sum(1 for _, ok, _ in results if ok)
    print(f"\n== {passed}/{len(results)} checks passed ==")
    sys.exit(0 if passed == len(results) else 1)


if __name__ == "__main__":
    main()
