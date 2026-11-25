# Datalab Marker OCR — User Guide

Marker (marker-pdf v2.0.0 + Surya OCR 2) is installed and running 24/7 on this machine.

## Where everything lives
| Item | Path / value |
|---|---|
| Install root | `/nvme0n1-disk/nvme01/datalab-OCR` |
| Python env | `/nvme0n1-disk/nvme01/datalab-OCR/.venv` |
| Config file | `/nvme0n1-disk/nvme01/datalab-OCR/.env` |
| Models (HuggingFace cache) | `/nvme0n1-disk/nvme01/datalab-OCR/hf_cache` |
| Models (S3/small) | `/nvme0n1-disk/nvme01/datalab-OCR/models` |
| Logs | `/nvme0n1-disk/nvme01/datalab-OCR/logs/` |
| Sample PDFs | `/nvme0n1-disk/nvme01/datalab-OCR/data/samples/` |
| Test scripts | `/nvme0n1-disk/nvme01/datalab-OCR/scripts/warmup.py`, `scripts/test_api.py` |

## Services (running 24/7, auto-restart on boot and crash)
| Service | URL | What it is |
|---|---|---|
| Marker API | `http://<this-host>:8000` | FastAPI OCR API (`/docs` = Swagger UI) |
| Marker WebUI (GUI) | `http://<this-host>:8501` | Streamlit interactive GUI |
| Surya vLLM server (Docker) | `http://127.0.0.1:8011` | GPU inference server for OCR/layout (port 8011) |

Manage them:
```bash
sudo systemctl status datalab-marker-api    # API status
sudo systemctl status datalab-marker-gui    # GUI status
sudo systemctl restart datalab-marker-api   # restart API
sudo systemctl restart datalab-marker-gui   # restart GUI
sudo journalctl -u datalab-marker-api -f    # live API logs
sudo journalctl -u datalab-marker-gui -f    # live GUI logs
docker logs -f surya-vllm                   # live vLLM logs
```

## 1) WebUI (easiest)
Open `http://<this-host>:8501` in a browser. Upload a PDF/image, choose options (page range, force OCR, output format markdown/json/html/chunks), click convert, download the result.

## 2) CLI
```bash
# One file -> markdown (default)
/nvme0n1-disk/nvme01/datalab-OCR/.venv/bin/marker_single /path/to/file.pdf --output_dir /path/to/out

# JSON output, specific pages, force OCR
/nvme0n1-disk/nvme01/datalab-OCR/.venv/bin/marker_single /path/file.pdf \
    --output_format json --page_range "0-3" --output_dir /path/to/out

# HTML output
/nvme0n1-disk/nvme01/datalab-OCR/.venv/bin/marker_single /path/file.pdf --output_format html --output_dir /path/to/out

# Folder of documents (multiprocessing)
/nvme0n1-disk/nvme01/datalab-OCR/.venv/bin/marker /path/to/folder --output_dir /path/to/out --workers 8
```
Modes: `--mode balanced` (highest quality, GPU) or `--mode fast` (cheaper/faster). `--force_ocr` re-OCRs everything (best for scans). Run `/nvme0n1-disk/nvme01/datalab-OCR/.venv/bin/marker_single --help` for all options.

## 3) API
Endpoints (full docs: `http://<host>:8000/docs`):
- `GET /` — info page
- `POST /marker` — JSON body, server-side file path
- `POST /marker/upload` — multipart file upload

Accepted params: `filepath`, `page_range`, `force_ocr`, `paginate_output`, `output_format` (`markdown|json|html|chunks`), `mode` (`balanced|fast`).

```bash
# Convert a file already on this server
curl -X POST http://localhost:8000/marker \
  -H "Content-Type: application/json" \
  -d '{"filepath":"/nvme0n1-disk/nvme01/datalab-OCR/data/samples/thinkpython.pdf",
       "page_range":"0,1","output_format":"markdown"}'

# Upload a file directly
curl -X POST http://localhost:8000/marker/upload \
  -F "output_format=json" -F "page_range=0" \
  -F "file=@/your/local/document.pdf"
```
Python example:
```python
import requests
r = requests.post("http://localhost:8000/marker", json={
    "filepath": "/nvme0n1-disk/nvme01/datalab-OCR/data/samples/thinkpython.pdf",
    "output_format": "markdown",
})
data = r.json()          # {"success": True, "format":..., "output":..., "images":..., "metadata":...}
print(data["output"])
```

Run the full endpoint test suite anytime:
```bash
/nvme0n1-disk/nvme01/datalab-OCR/.venv/bin/python \
    /nvme0n1-disk/nvme01/datalab-OCR/scripts/test_api.py
```

## About API keys
- **The local API server on :8000 requires NO API key.** It is unauthenticated, bound to `0.0.0.0` — anyone on this network who can reach port 8000 can use it. Keep the firewall closed to the internet if that's a concern.
- API keys are only needed if you use Marker's optional **hybrid LLM mode** (`--use_llm`) which calls an external model to improve accuracy. Supported services and the env vars they read (set them in `.env`):
  - Gemini: `GOOGLE_API_KEY` / `--gemini_api_key`
  - OpenAI-compatible: `OPENAI_API_KEY` + `OPENAI_BASE_URL` + `OPENAI_MODEL`
  - Anthropic Claude: `ANTHROPIC_API_KEY` + `CLAUDE_MODEL_NAME`
  - OpenRouter: `OPENROUTER_API_KEY`
- **Ollama** is already running on this machine at `http://localhost:11434` (models: `qwen3-coder:30b`, `verif_sys:latest`). You can use it without any key:
  ```bash
  /nvme0n1-disk/nvme01/datalab-OCR/.venv/bin/marker_single file.pdf --use_llm \
      --llm_service marker.services.ollama.OllamaService \
      --ollama_base_url http://localhost:11434 --ollama_model qwen3-coder:30b
  ```
  (These commands don't block the API server; they run independently.)

## GPU / performance
- GPU 1 (of 3) is used for inference via the vLLM container; small models run on `cuda:1`. ~12 GB VRAM reserved, ~7 GB headroom.
- First conversion after a cold boot takes ~2–3 min while vLLM loads the model. After that it's fast (~0.5–3 s/page depending on content and options).
- To switch the GPU used, edit `VLLM_GPUS` and `TORCH_DEVICE` in `.env`, restart the container and services:
  ```bash
  sudo systemctl restart datalab-marker-api datalab-marker-gui
  docker rm -f surya-vllm   # re-created on next API/GUI request with new settings
  ```

## Troubleshooting
- **API returns 500 on unknown `output_format`**: only `markdown`, `json`, `html`, `chunks` are valid (stock behavior).
- **"vllm server failed to become healthy"**: check `docker logs surya-vllm` and `docker ps`; the container restarts automatically (`unless-stopped`).
- **Out of GPU memory**: lower `VLLM_GPU_MEMORY_UTILIZATION` in `.env` (e.g. 0.35) and restart.
- **Garbled text on scans**: add `"force_ocr": true` (API) or `--force_ocr` (CLI).

## Model download / verification proof
Warm-up and verification completed: markdown/json/html/chunks conversions, OCR (force_ocr), pagination, multipart upload, and error handling all pass (12/12 in `scripts/test_api.py`). Original services (HeyGem, Wan2GP, voxcpm, ai-document-presentation v2/v3, ollama, cloud-checker, gap-patcher, docker) were verified still running after install.
