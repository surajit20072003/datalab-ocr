# datalab-OCR

Self-hosted [Datalab Marker](https://github.com/datalab-to/marker) (PDF/image/Office to Markdown, HTML or JSON) with the
Surya OCR model served by vLLM. This repo holds the installer, config and a small gateway. Marker and Surya come
from PyPI at pinned versions (`marker-pdf 2.0.0`, `surya-ocr 0.22.1`, `torch 2.8.0+cu129`).

Runs on one GPU by default (`--gpu N` to choose another).

## Install

```bash
sudo cp -r datalab-OCR /opt/        # the service users must be able to read the folder
cd /opt/datalab-OCR
sudo bash install.sh                # --help for options
sudo bash verify.sh --ocr           # health check plus a real scanned-image test
```

## Parts

| Part | Address | Notes |
|---|---|---|
| **Gateway** (use this) | `127.0.0.1:8000` | API key, uploads only, starts and stops OCR |
| Marker API | `127.0.0.1:8001` | no authentication, this server only |
| Marker web GUI | `127.0.0.1:8501` | no authentication, this server only |
| OCR engine, container `surya-vllm` | `127.0.0.1:8011` | started on demand, stopped when idle |

## Use

```bash
curl -X POST http://127.0.0.1:8000/marker/upload \
  -H "X-API-Key: $KEY" -F "output_format=markdown" -F "file=@document.pdf"
```

Fields: `file`, `output_format` (`markdown|json|html|chunks`), `page_range`, `force_ocr`,
`paginate_output`, `mode` (`balanced|fast`). The key is `DATALAB_API_KEY` in `.env`.

* The first request after an idle period waits while the OCR engine starts.
* The gateway runs one conversion at a time.
* For `json` and `chunks`, only a completely empty result counts as "no text".
* Errors: `401` key, `413` too large, `422` conversion failed or produced no text, `503` OCR could not
  start (often: another app is using the GPU).
* The web GUI does not start OCR. Call `POST /ocr/start` (with the key) first. OCR stops again after
  the idle time, which GUI use does not reset; without it, scans in the GUI come back empty.

## Settings (`.env`)

| Variable | Default | |
|---|---|---|
| `OCR_IDLE_STOP_SECONDS` | `300` | `0` keeps OCR running |
| `OCR_EXTRA_FREE_GB` | `2` | OCR starts only if free GPU memory >= fraction x total + this |
| `VLLM_GPU_MEMORY_UTILIZATION` | `0.5` | used when the container is created: after a change `docker rm surya-vllm`, then re-run `install.sh` |
| `DATALAB_MAX_UPLOAD_MB` | `100` | |

After editing: `sudo systemctl restart datalab-ocr-gateway`.

## Security

* Only the gateway is meant to be reached from outside (through a tunnel or reverse proxy with HTTPS).
  Never expose ports 8001, 8501 or 8011: they have no authentication, and Marker's `/marker`
  converts any file path on the server.
* Marker runs as `datalab` (no Docker, no sudo). The gateway runs as `datalab-gw`, which is in the
  `docker` group to start and stop OCR. **That group is effectively root.**
* The key is shared: anyone who has it can use the GPU.

## Limits

* The GPU memory check happens only when OCR starts. It does not coordinate with other GPU apps
  afterwards.
* Marker's own models also use GPU memory while its service runs.
* Needs Docker with nvidia-container-toolkit and an NVIDIA GPU with about 24 GB.
* Marker/Surya model weights have their own license terms; check them for commercial use.

## Tests

`python tests/test_gateway.py` (fakes, no GPU) and `sudo .venv/bin/python scripts/test_api.py` (real install).
