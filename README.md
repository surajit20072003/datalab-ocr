# datalab-OCR

Self-hosted [Datalab Marker](https://github.com/datalab-to/marker) (PDF/image/Office to Markdown, HTML or JSON) with the
Surya OCR model served by vLLM. This repo holds only the installer and config. Marker and Surya are installed
from PyPI at pinned versions (`marker-pdf 2.0.0`, `surya-ocr 0.22.1`, `torch 2.8.0+cu129`).

```bash
git clone <this repo> datalab-OCR && cd datalab-OCR
bash install.sh            # venv, packages, models, vLLM container, systemd services   (--help for options)
bash verify.sh             # health check;  bash verify.sh --ocr  adds a real scanned-image test
```

| Part | Where |
|---|---|
| Marker API (`/marker`, `/marker/upload`, `/docs`) | port 8000 |
| Marker web GUI (Streamlit) | port 8501 |
| OCR engine: Docker container `surya-vllm` (vLLM, ~12 GB of GPU memory) | port 8011, created by the installer, **started on demand** |

* **Scanned pages need the `surya-vllm` container running.** `ai-document-presentation-v3` starts and stops it
  automatically. If you call the API yourself while it is stopped, scans come back as `success: true` with empty text.
  Start it with `docker start surya-vllm` (about 90 s to become ready), stop it with `docker stop surya-vllm`.
* **No authentication** on the API or the GUI. Keep them on a private network or behind a firewall
  (`bash install.sh --bind 127.0.0.1` keeps them local).
* GPU: `VLLM_GPUS` / `TORCH_DEVICE` in `.env` are the GPU **index** (the installer picks 1 on a multi-GPU machine, 0 on a single GPU).
* Needs Docker with the NVIDIA runtime, an NVIDIA GPU with 24 GB, and about 40 GB of disk (the vLLM image is 23 GB).
* Marker/Surya model weights have their own license terms (see Datalab's repository); check them for commercial use.

See `USAGE_GUIDE.md` for day-to-day usage (paths in it refer to the original server).
