"""Gateway tests with a fake Docker, GPU and Marker. Needs: fastapi python-multipart requests httpx<0.28
Run: python tests/test_gateway.py"""
import os
import subprocess
import sys
import threading
import time

os.environ.update(DATALAB_API_KEY="k" * 32, OCR_IDLE_STOP_SECONDS="300", DATALAB_MAX_UPLOAD_MB="1")
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.dont_write_bytecode = True
import gateway as g
from fastapi.testclient import TestClient

fails = 0


def check(name, cond, extra=""):
    global fails
    print(("PASS " if cond else "FAIL ") + name + ("" if cond else f"  [{extra}]"))
    fails += not cond


class World:
    state, free, starts, stops, start_ok, healthy = "exited", 21.0, 0, 0, True, True
    answer = {"success": True, "output": "hello"}
    sent, running_now, most_at_once = [], 0, 0


w = World()


def docker(*args, timeout=0):
    out = ""
    if args[0] == "inspect":
        out = w.state
    elif args[0] == "start":
        w.starts += 1
        if w.start_ok:
            w.state = "running"
    elif args[0] == "stop":
        w.stops += 1
        w.state = "exited"
    return subprocess.CompletedProcess(args, 0 if (w.start_ok or args[0] != "start") else 1, out, "no start")


class Reply:
    status_code = 200

    def json(self):
        return w.answer


def post(url, data=None, files=None, timeout=0):
    w.running_now += 1
    w.most_at_once = max(w.most_at_once, w.running_now)
    time.sleep(0.05)
    w.sent.append((url, data, files["file"][0], w.state))
    w.running_now -= 1
    return Reply()


g.engine._docker = docker
g.engine.ready = lambda: w.state == "running" and w.healthy
g.engine._gpu_memory_gb = lambda: (w.free, 24.0)
g.requests.post = post
api = TestClient(g.app)
H = {"X-API-Key": "k" * 32}


def send(name="a.pdf", headers=H, **data):
    return api.post("/marker/upload", headers=headers, data=data, files={"file": (name, b"x")})


r = send(headers={})
check("no key: 401, OCR not started", r.status_code == 401 and w.starts == 0, r.text)
check("wrong key: 401", send(headers={"X-API-Key": "bad"}).status_code == 401)
check("server-path endpoint /marker is not exposed",
      api.post("/marker", headers=H, json={"filepath": "/etc/passwd"}).status_code == 404)
check("too large: 413", api.post("/marker/upload", headers={**H, "content-length": str(5 << 20)}, content=b"x").status_code == 413)
check("bad output_format: 400, OCR not started", send(output_format="exe").status_code == 400 and w.starts == 0)
check("no extension: 400", send(name="noext").status_code == 400)

r = send(name="../../etc/evil.PDF", force_ocr="true", page_range="0")
check("request starts OCR and converts", r.status_code == 200 and w.starts == 1, r.text)
url, data, filename, state = w.sent[-1]
check("OCR was running when Marker was called", state == "running", state)
check("client file name is replaced", filename.startswith("upload_") and filename.endswith(".pdf") and "/" not in filename, filename)
check("options are forwarded", data["force_ocr"] == "true" and data["page_range"] == "0" and url.endswith("/marker/upload"), data)
send()
check("running engine is reused", w.starts == 1)

w.answer = {"success": True, "output": "   "}
check("empty 'success' becomes an error", send().status_code == 422)
for label, output in [("picture placeholder only", "![](_page_0_Picture_1.jpeg)"),
                      ("page separator only", "\n\n{0}------------------------------------------------\n\n"),
                      ("html without text", "<html><head><title>x</title></head><body><img src='a.jpg'></body></html>")]:
    w.answer = {"success": True, "output": output}
    check(f"{label} becomes an error", send().status_code == 422)
w.answer = {"success": True, "output": "![](a.jpeg)\n\nInvoice 42"}
check("text next to a picture is accepted", send().status_code == 200)
w.answer = {"success": False, "error": "boom"}
r = send()
check("Marker failure becomes an error", r.status_code == 422 and "boom" in r.text, r.text)
w.answer = {"success": True, "output": "hello"}

check("not stopped while recently used", not g.engine.stop_if_idle())
g.engine.last_used -= 1000
with g.engine:
    g.engine.last_used -= 1000
    check("never stopped while a job is active", not g.engine.stop_if_idle())
g.engine.last_used -= 1000
check("stopped after being idle", g.engine.stop_if_idle() and w.state == "exited")
check("job counter back to zero", g.engine.active == 0)

w.free, before = 6.0, w.starts
r = send()
check("GPU busy: 503, OCR not started", r.status_code == 503 and "GPU memory" in r.text and w.starts == before, r.text)
w.free, w.start_ok = 21.0, False
r = send()
check("start failure: 503", r.status_code == 503 and "Could not start" in r.text, r.text)
w.start_ok, w.healthy = True, False
g.START_TIMEOUT = 1
r = send()
check("never ready: 503 and container stopped", r.status_code == 503 and w.state == "exited", r.text)
w.healthy, w.state = True, "missing"
check("missing container: 503", send().status_code == 503)
w.state = "exited"
check("job counter still zero after failures", g.engine.active == 0, g.engine.active)

w.most_at_once, before, results = 0, w.starts, []
threads = [threading.Thread(target=lambda: results.append(send().status_code)) for _ in range(6)]
[t.start() for t in threads]
[t.join() for t in threads]
check("6 requests at once: all succeed, one start, one at a time",
      results == [200] * 6 and w.starts == before + 1 and w.most_at_once == 1, (results, w.starts - before, w.most_at_once))
check("/ocr/start needs the key", api.post("/ocr/start").status_code == 401)
check("/ocr/start with key", api.post("/ocr/start", headers=H).json().get("status") == "ready")
sys.exit(1 if fails else 0)
