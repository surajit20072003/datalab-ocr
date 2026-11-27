"""
gateway.py: the only entry point meant for other apps (and for a tunnel).

  GET  /health          public: is the gateway up, is Marker up, state of the OCR container
  POST /marker/upload   convert an uploaded file          (needs X-API-Key)
  POST /ocr/start       start OCR, e.g. before using the web page   (needs X-API-Key)

Marker itself listens on this machine only. Its /marker endpoint, which converts any file
path on the server, is deliberately NOT exposed here.

The OCR engine (docker container surya-vllm) is started when a request arrives and stopped
after it has been idle. Without it Marker answers scans with success and EMPTY text, so a
request fails with a clear error when it cannot be started, and an empty result is an error.
"""
import hmac
import logging
import os
import re
import subprocess
import threading
import time

import requests
from fastapi import FastAPI, File, Form, HTTPException, UploadFile
from fastapi.responses import JSONResponse

logging.basicConfig(level=logging.INFO, format="%(asctime)s [%(levelname)s] %(message)s")
log = logging.getLogger("gateway")

API_KEY = os.getenv("DATALAB_API_KEY", "").strip()
if len(API_KEY) < 16:
    raise RuntimeError("Set DATALAB_API_KEY to a random value of at least 16 characters")

MARKER_URL = os.getenv("MARKER_INTERNAL_URL", "http://127.0.0.1:8001").rstrip("/")
OCR_URL = os.getenv("SURYA_INFERENCE_URL", "http://127.0.0.1:8011/v1").rstrip("/")
CONTAINER = os.getenv("OCR_CONTAINER", "surya-vllm")
GPU = os.getenv("VLLM_GPUS", "0")
MEMORY_FRACTION = float(os.getenv("VLLM_GPU_MEMORY_UTILIZATION", "0.5"))
EXTRA_FREE_GB = float(os.getenv("OCR_EXTRA_FREE_GB", "2"))
IDLE_STOP_SECONDS = int(os.getenv("OCR_IDLE_STOP_SECONDS", "300"))
START_TIMEOUT = int(os.getenv("OCR_START_TIMEOUT_SECONDS", "360"))
JOB_TIMEOUT = int(os.getenv("OCR_JOB_TIMEOUT_SECONDS", "1800"))
MAX_UPLOAD_MB = int(os.getenv("DATALAB_MAX_UPLOAD_MB", "100"))
OUTPUT_FORMATS = {"markdown", "json", "html", "chunks"}


class OCREngine:
    """Starts the OCR container on demand and stops it when nothing uses it."""

    def __init__(self):
        self.lock = threading.Lock()          # one start/stop at a time
        self.count_lock = threading.Lock()
        self.active = 0
        self.last_used = time.time()

    @staticmethod
    def _docker(*args, timeout=120):
        return subprocess.run(["docker", *args], capture_output=True, text=True, timeout=timeout)

    def state(self) -> str:
        result = self._docker("inspect", "-f", "{{.State.Status}}", CONTAINER, timeout=20)
        return result.stdout.strip() if result.returncode == 0 else "missing"

    @staticmethod
    def ready() -> bool:
        try:
            return requests.get(f"{OCR_URL}/models", timeout=3).status_code == 200
        except requests.RequestException:
            return False

    @staticmethod
    def _gpu_memory_gb():
        out = subprocess.run(
            ["nvidia-smi", f"--id={GPU}", "--query-gpu=memory.free,memory.total",
             "--format=csv,noheader,nounits"], capture_output=True, text=True, timeout=20, check=True).stdout
        free, total = (int(x) / 1024 for x in out.split(","))
        return free, total

    def ensure_running(self):
        """Return when the engine answers. Raises HTTPException(503) if it cannot."""
        with self.lock:
            state = self.state()
            if state == "missing":
                raise HTTPException(503, f"OCR container {CONTAINER!r} does not exist. Run install.sh.")
            if state == "running" and self.ready():
                return
            if state != "running":
                free, total = self._gpu_memory_gb()
                need = total * MEMORY_FRACTION + EXTRA_FREE_GB
                if free < need:
                    raise HTTPException(
                        503, f"Not enough free GPU memory to start OCR: {free:.1f} GB free, about "
                             f"{need:.1f} GB needed. Another app is using the GPU; try again later.")
                log.info("Starting %s", CONTAINER)
                started = self._docker("start", CONTAINER)
                if started.returncode != 0:
                    raise HTTPException(503, f"Could not start OCR: {started.stderr.strip()[:300]}")
            deadline = time.time() + START_TIMEOUT
            while time.time() < deadline:
                if self.ready():
                    log.info("OCR engine ready")
                    self.last_used = time.time()
                    return
                if self.state() != "running":
                    break
                time.sleep(3)
            self._docker("stop", CONTAINER)
            raise HTTPException(503, "The OCR engine did not become ready. See: docker logs " + CONTAINER)

    def __enter__(self):
        with self.count_lock:
            self.active += 1      # counted first, so the idle check cannot stop it in between
        try:
            self.ensure_running()
        except BaseException:
            self.__exit__()
            raise
        return self

    def __exit__(self, *_):
        with self.count_lock:
            self.active -= 1
            self.last_used = time.time()

    def stop_if_idle(self) -> bool:
        with self.lock:
            with self.count_lock:
                idle = self.active == 0 and time.time() - self.last_used >= IDLE_STOP_SECONDS
            if not idle or self.state() != "running":
                return False
            log.info("OCR idle for %ss: stopping %s", IDLE_STOP_SECONDS, CONTAINER)
            self._docker("stop", CONTAINER)
            return True

    def watch(self):
        while True:
            time.sleep(15)
            try:
                if IDLE_STOP_SECONDS > 0:
                    self.stop_if_idle()
            except Exception as exc:      # the watcher must keep running
                log.warning("Idle check failed: %s", exc)


engine = OCREngine()
job_slot = threading.Lock()               # one conversion at a time on the shared GPU
threading.Thread(target=engine.watch, daemon=True).start()

app = FastAPI(title="datalab-OCR", description="Upload-only gateway in front of Marker. "
                                               "Send the key in the X-API-Key header.")


@app.middleware("http")
async def guard(request, call_next):
    """Key and size are checked from the headers, before any of the body is read."""
    if request.method == "POST":
        key = request.headers.get("x-api-key", "")
        if not hmac.compare_digest(key.encode(), API_KEY.encode()):
            return JSONResponse({"detail": "Invalid or missing X-API-Key header"}, status_code=401)
        if "chunked" in request.headers.get("transfer-encoding", "").lower():
            return JSONResponse({"detail": "Content-Length is required"}, status_code=411)
        try:
            length = int(request.headers.get("content-length", "0"))
        except ValueError:
            return JSONResponse({"detail": "Invalid Content-Length"}, status_code=400)
        if length > MAX_UPLOAD_MB * 1024 * 1024:
            return JSONResponse({"detail": f"Request too large (limit {MAX_UPLOAD_MB} MB)"}, status_code=413)
    return await call_next(request)


@app.get("/health")
def health():
    try:
        marker_up = requests.get(f"{MARKER_URL}/docs", timeout=3).status_code == 200
    except requests.RequestException:
        marker_up = False
    return {"status": "healthy" if marker_up else "degraded", "marker": marker_up,
            "ocr_container": engine.state()}


@app.post("/ocr/start")
def start_ocr():
    with engine:
        pass
    return {"status": "ready", "stops_after_idle_seconds": IDLE_STOP_SECONDS}


def _has_text(output) -> bool:
    """False for empty output, also when only picture placeholders or page breaks are left."""
    if not isinstance(output, str):
        return bool(output)           # json / chunks: only a completely empty result is detected
    text = re.sub(r"!\[[^\]]*\]\([^)]*\)", " ", output)     # markdown pictures
    text = re.sub(r"^\{\d+\}-{10,}\s*$", " ", text, flags=re.M)  # page separators
    text = re.sub(r"<(style|script|title)\b.*?</\1>", " ", text, flags=re.S | re.I)
    text = re.sub(r"<[^>]*>", " ", text)                       # html tags
    return any(c.isalnum() for c in text)


@app.post("/marker/upload")
def upload(
    file: UploadFile = File(...),
    page_range: str = Form(None),
    force_ocr: bool = Form(False),
    paginate_output: bool = Form(False),
    output_format: str = Form("markdown"),
    mode: str = Form(None),
):
    if output_format not in OUTPUT_FORMATS:
        raise HTTPException(400, f"output_format must be one of: {', '.join(sorted(OUTPUT_FORMATS))}")
    # Only the extension of the client's file name is passed on
    extension = os.path.splitext(file.filename or "")[1].lower()
    if not (1 < len(extension) <= 8 and extension[1:].isalnum()):
        raise HTTPException(400, "The file name needs an extension such as .pdf or .png")
    data = {"force_ocr": str(force_ocr).lower(), "paginate_output": str(paginate_output).lower(),
            "output_format": output_format}
    if page_range:
        data["page_range"] = page_range
    if mode:
        data["mode"] = mode

    with job_slot, engine:
        try:
            response = requests.post(
                f"{MARKER_URL}/marker/upload", data=data, timeout=JOB_TIMEOUT,
                files={"file": (f"upload_{os.urandom(8).hex()}{extension}", file.file)})
            result = response.json()
        except (requests.RequestException, ValueError) as exc:
            log.error("Marker request failed: %s", exc)
            raise HTTPException(502, "Marker did not give a valid answer. See the Marker log.")
        # If the engine died during the job, an "empty success" must not be trusted
        engine_alive = engine.ready()

    if response.status_code != 200 or not result.get("success"):
        raise HTTPException(422, f"Conversion failed: {str(result.get('error', response.status_code))[:500]}")
    if not engine_alive:
        raise HTTPException(503, "The OCR engine stopped during the conversion. Try again.")
    if not _has_text(result.get("output")):
        raise HTTPException(422, "Conversion produced no text (a blank page, or OCR failed).")
    return result
