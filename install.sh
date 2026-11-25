#!/usr/bin/env bash
# =============================================================================
#  datalab-OCR — One-Click Installer for a self-hosted Datalab Marker OCR server
#
#    git clone <this repo> datalab-OCR && cd datalab-OCR && bash install.sh
#
#  What you get: Marker API (:8000, /marker and /marker/upload), Marker web GUI (:8501), and a
#  `surya-vllm` Docker container (vLLM serving the Surya OCR model on :8011) that is created here
#  but started on demand (by ai-document-presentation-v3, or by Surya itself) and stopped when idle.
#
#  Options:
#    --gpu N             GPU index for OCR (default: 1 if the machine has 2+ GPUs, else 0)
#    --gpu-type TYPE     vLLM tuning profile: 4090 | 5090 | 3090 | l4 | a10 | l40s | a100 | h100 ... (default 4090)
#    --api-port PORT     Marker API port (default 8000)      --gui-port PORT   web GUI port (default 8501)
#    --bind ADDR         listen address for API+GUI (default 0.0.0.0; use 127.0.0.1 to keep them private)
#    --skip-models       do not pre-download the Surya models (~1.5 GB; they download on first use)
#    --skip-image        do not pull/create the vLLM Docker image/container (23 GB image)
#    --no-service        do not install systemd units (run `.venv/bin/marker_server` yourself)
#    --force-service     replace existing, different systemd units (old ones are backed up)
#    --no-start          install everything but do not start the services
#    --help
#
#  Safe to re-run: an existing .env, venv, model cache, Docker container or systemd unit is never
#  overwritten or deleted. NOTE: the Marker API and GUI have NO authentication. Keep them on a private
#  network / behind a firewall, or use --bind 127.0.0.1.
# =============================================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
success() { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="$SCRIPT_DIR"
VENV_DIR="$INSTALL_DIR/.venv"
HF_CACHE="$INSTALL_DIR/hf_cache"
SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo"
RUN_USER="${SUDO_USER:-$(id -un)}"

# Known-good versions (from the working server, 2026-11)
TORCH_INDEX="${TORCH_INDEX:-https://download.pytorch.org/whl/cu129}"
TORCH_PKGS=(${TORCH_PKGS:-torch==2.8.0 torchvision==0.23.0})
VLLM_IMAGE="${VLLM_DOCKER_IMAGE:-vllm/vllm-openai:v0.20.1}"
SURYA_MODEL="${SURYA_MODEL_CHECKPOINT:-datalab-to/surya-ocr-2}"
MODEL_REPOS=(datalab-to/surya-ocr-2 datalab-to/surya_layout2)
MODEL_MIN_BYTES="${MODEL_MIN_BYTES:-1000000000}"   # surya-ocr-2 alone is ~1.3 GB

ARG_GPU=""; GPU_TYPE="4090"; API_PORT=8000; GUI_PORT=8501; BIND="0.0.0.0"
SKIP_MODELS=false; SKIP_IMAGE=false; INSTALL_SERVICE=true; FORCE_SERVICE=false; DO_START=true
while [ $# -gt 0 ]; do
    case "$1" in
        --gpu)           ARG_GPU="${2:?--gpu needs a value}";           shift 2 ;;
        --gpu-type)      GPU_TYPE="${2:?--gpu-type needs a value}";     shift 2 ;;
        --api-port)      API_PORT="${2:?--api-port needs a value}";     shift 2 ;;
        --gui-port)      GUI_PORT="${2:?--gui-port needs a value}";     shift 2 ;;
        --bind)          BIND="${2:?--bind needs a value}";             shift 2 ;;
        --skip-models)   SKIP_MODELS=true;    shift ;;
        --skip-image)    SKIP_IMAGE=true;     shift ;;
        --no-service)    INSTALL_SERVICE=false; shift ;;
        --force-service) FORCE_SERVICE=true;  shift ;;
        --no-start)      DO_START=false;      shift ;;
        -h|--help)       sed -n '2,28p' "$0"; exit 0 ;;
        *) error "Unknown option: $1 (try --help)" ;;
    esac
done

echo ""
echo -e "${CYAN}══════════════  datalab-OCR — One-Click Installer  ══════════════${NC}"
[ -f "$INSTALL_DIR/requirements.txt" ] || error "Run this from the datalab-OCR repo (requirements.txt not found)."

# ── Step 1: prerequisites ────────────────────────────────────────────────────
info "── Step 1: prerequisites ──"
if ! $SKIP_IMAGE; then
    command -v docker &>/dev/null || error "Docker is required for the OCR container. Install it first: https://docs.docker.com/engine/install/ (or use --skip-image)"
    docker info 2>/dev/null | grep -qi nvidia || warn "Docker has no NVIDIA runtime: install nvidia-container-toolkit, or the OCR container cannot use the GPU."
fi
NGPU=0; command -v nvidia-smi &>/dev/null && NGPU=$(nvidia-smi -L 2>/dev/null | wc -l)
[ "$NGPU" -gt 0 ] || warn "nvidia-smi found no GPU: OCR needs one."
if [ -n "$ARG_GPU" ]; then OCR_GPU="$ARG_GPU"; elif [ "$NGPU" -ge 2 ]; then OCR_GPU=1; else OCR_GPU=0; fi
[[ "$OCR_GPU" =~ ^[0-9]+$ ]] || error "--gpu must be a number, got '$OCR_GPU'"
[ "$NGPU" -eq 0 ] || [ "$OCR_GPU" -lt "$NGPU" ] || error "--gpu $OCR_GPU does not exist (this machine has $NGPU GPU(s): 0..$((NGPU-1)))"
success "GPUs: $NGPU | OCR will use GPU $OCR_GPU (profile $GPU_TYPE)"

# ── Step 2: Python 3.11 ──────────────────────────────────────────────────────
info "── Step 2: Python 3.11 ──"
PYTHON311="$(command -v python3.11 2>/dev/null || true)"
if [ -n "$PYTHON311" ] && ! "$PYTHON311" --version &>/dev/null; then warn "$PYTHON311 is broken; using uv instead"; PYTHON311=""; fi
if [ -z "$PYTHON311" ]; then
    if ! command -v uv &>/dev/null; then curl -LsSf https://astral.sh/uv/install.sh | sh; export PATH="$HOME/.local/bin:$PATH"; fi
    command -v uv &>/dev/null || error "Could not install uv (https://docs.astral.sh/uv/)"
    PYTHON311="$(uv python find 3.11 2>/dev/null || true)"
    if [ -z "$PYTHON311" ] || [ ! -x "$PYTHON311" ]; then uv python install 3.11; PYTHON311="$(uv python find 3.11)"; fi
fi
success "Python: $("$PYTHON311" --version 2>&1) ($PYTHON311)"

# ── Step 3: venv + packages ──────────────────────────────────────────────────
info "── Step 3: venv and packages ──"
if [ ! -d "$VENV_DIR" ]; then
    "$PYTHON311" -m venv "$VENV_DIR"
elif [ ! -f "$VENV_DIR/pyvenv.cfg" ]; then
    warn "venv has no pyvenv.cfg (broken): repairing in place, keeping its packages"
    "$PYTHON311" -m venv "$VENV_DIR"
else
    success "venv already exists — reusing"
fi
VENV_PYTHON="$VENV_DIR/bin/python3.11"
[ -x "$VENV_PYTHON" ] || error "venv python not found at $VENV_PYTHON"
"$VENV_PYTHON" -m pip install --upgrade pip wheel setuptools --quiet
if "$VENV_PYTHON" -c "import torch,sys; sys.exit(0 if torch.cuda.is_available() else 1)" 2>/dev/null; then
    success "PyTorch with CUDA already installed"
else
    info "Installing PyTorch ${TORCH_PKGS[*]} (CUDA 12.9, ~3 GB)..."
    "$VENV_PYTHON" -m pip install "${TORCH_PKGS[@]}" --index-url "$TORCH_INDEX" --extra-index-url https://pypi.org/simple --quiet
fi
info "Installing Marker and Surya (pinned)..."
"$VENV_PYTHON" -m pip install -r "$INSTALL_DIR/requirements.txt" --quiet
success "Packages installed"

# ── Step 4: .env (created only when missing) ─────────────────────────────────
info "── Step 4: .env ──"
mkdir -p "$INSTALL_DIR/logs" "$INSTALL_DIR/output" "$INSTALL_DIR/models" "$HF_CACHE" "$INSTALL_DIR/apps/api/uploads"
if [ -f "$INSTALL_DIR/.env" ]; then
    success ".env already exists — kept as is"
else
    ( umask 077; cat > "$INSTALL_DIR/.env" <<EOF
# datalab-OCR — created by install.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ). No secrets in here.
SURYA_INFERENCE_BACKEND=vllm
SURYA_INFERENCE_URL=http://127.0.0.1:8011/v1
SURYA_INFERENCE_KEEP_ALIVE=1
VLLM_GPUS=$OCR_GPU
TORCH_DEVICE=cuda:$OCR_GPU
VLLM_GPU_TYPE=$GPU_TYPE
VLLM_GPU_MEMORY_UTILIZATION=0.5
VLLM_DTYPE=bfloat16
VLLM_ENABLE_MTP=false
MODEL_CACHE_DIR=$INSTALL_DIR/models
HF_HOME=$HF_CACHE
HF_HUB_CACHE=$HF_CACHE/hub
DOCKER_HF_CACHE_PATH=$HF_CACHE
OUTPUT_DIR=$INSTALL_DIR/output
EOF
    )
    chown "$RUN_USER" "$INSTALL_DIR/.env" 2>/dev/null || true
    success ".env created"
fi
env_get() { grep -E "^$1=" "$INSTALL_DIR/.env" 2>/dev/null | tail -1 | cut -d= -f2- | sed -E 's/\r$//'; }
OCR_GPU="$(env_get VLLM_GPUS)"; OCR_GPU="${OCR_GPU:-0}"          # the .env in use wins
HF_CACHE="$(env_get HF_HOME)"; HF_CACHE="${HF_CACHE:-$INSTALL_DIR/hf_cache}"

# ── Step 5: Surya models (verified) ──────────────────────────────────────────
info "── Step 5: Surya models ──"
dir_bytes() { du -sb "$1" 2>/dev/null | cut -f1 || echo 0; }
MAIN_DIR="$HF_CACHE/hub/models--${MODEL_REPOS[0]//\//--}"
if [ -d "$MAIN_DIR" ] && [ "$(dir_bytes "$MAIN_DIR")" -ge "$MODEL_MIN_BYTES" ]; then
    success "Models present ($(du -sh "$MAIN_DIR" | cut -f1) for ${MODEL_REPOS[0]})"
elif $SKIP_MODELS; then
    warn "--skip-models: models download on first use"
else
    info "Downloading ${MODEL_REPOS[*]} (~1.5 GB)..."
    if HF_HOME="$HF_CACHE" "$VENV_PYTHON" -c "
from huggingface_hub import snapshot_download
for r in '${MODEL_REPOS[*]}'.split(): snapshot_download(r)" && [ "$(dir_bytes "$MAIN_DIR")" -ge "$MODEL_MIN_BYTES" ]; then
        success "Models downloaded"
    else
        warn "Model download failed or incomplete: they will be retried on first use, or re-run this script."
    fi
fi

# ── Step 6: vLLM container (created, never started or deleted here) ──────────
info "── Step 6: surya-vllm container ──"
if $SKIP_IMAGE; then
    info "--skip-image: not touching Docker"
else
    if docker image inspect "$VLLM_IMAGE" &>/dev/null; then success "Image present: $VLLM_IMAGE"
    else info "Pulling $VLLM_IMAGE (about 23 GB: this takes a while)..."; docker pull "$VLLM_IMAGE" || error "docker pull failed"; fi
    if docker inspect surya-vllm &>/dev/null; then
        success "Container 'surya-vllm' already exists — kept as is"
    else
        docker create --name surya-vllm --gpus "device=$OCR_GPU" -p 8011:8000 \
            -v "$HF_CACHE:/root/.cache/huggingface" "$VLLM_IMAGE" \
            --model "$SURYA_MODEL" --no-enforce-eager --max-num-seqs 32 --dtype bfloat16 \
            --max-model-len 18000 --max-num-batched-tokens 8192 --gpu-memory-utilization 0.5 \
            --enable-prefix-caching --mm-processor-kwargs '{"min_pixels": 3136, "max_pixels": 6291456}' \
            --served-model-name "$SURYA_MODEL" >/dev/null
        success "Container 'surya-vllm' created on GPU $OCR_GPU (stopped; started on demand)"
    fi
fi

# ── Step 7: systemd units ────────────────────────────────────────────────────
UNITS_CHANGED=false
write_unit() { # write_unit <name> <description> <workdir> <execstart>
    local name=$1 desc=$2 wd=$3 exec=$4 file="${UNIT_DIR:-/etc/systemd/system}/$1.service" tmp; tmp="$(mktemp)"
    cat > "$tmp" <<EOF
[Unit]
Description=$desc
Documentation=https://github.com/datalab-to/marker
After=docker.service network-online.target
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
User=$RUN_USER
WorkingDirectory=$wd
EnvironmentFile=$INSTALL_DIR/.env
Environment=HOME=$(getent passwd "$RUN_USER" | cut -d: -f6 2>/dev/null || echo "$HOME")
Environment=PATH=$VENV_DIR/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=$exec
Restart=always
RestartSec=5
TimeoutStartSec=300
LimitNOFILE=65535
StandardOutput=append:$INSTALL_DIR/logs/$name.log
StandardError=append:$INSTALL_DIR/logs/$name.log

[Install]
WantedBy=multi-user.target
EOF
    if [ ! -f "$file" ]; then $SUDO cp "$tmp" "$file"; UNITS_CHANGED=true; success "$name.service installed"
    elif cmp -s "$tmp" "$file"; then success "$name.service already up to date"
    elif $FORCE_SERVICE; then $SUDO cp "$file" "$file.bak.$(date +%s)"; $SUDO cp "$tmp" "$file"; UNITS_CHANGED=true; success "$name.service replaced (old one backed up)"
    else warn "$name.service exists and differs: left untouched (use --force-service to replace)"; fi
    rm -f -- "$tmp"
}
if $INSTALL_SERVICE && command -v systemctl &>/dev/null; then
    info "── Step 7: systemd services ──"
    mkdir -p "$INSTALL_DIR/apps/gui"
    write_unit datalab-marker-api "Datalab Marker OCR API Server (FastAPI)" "$INSTALL_DIR/apps/api" "$VENV_DIR/bin/marker_server --host $BIND --port $API_PORT"
    write_unit datalab-marker-gui "Datalab Marker OCR WebUI (Streamlit)"    "$INSTALL_DIR/apps/gui" "$VENV_DIR/bin/marker_gui -- --server.address $BIND --server.port $GUI_PORT"
    $SUDO systemctl daemon-reload
    $SUDO systemctl enable datalab-marker-api datalab-marker-gui >/dev/null 2>&1 || true
    # log rotation (only if missing)
    LR_DIR="${LOGROTATE_DIR:-/etc/logrotate.d}"
    if [ -d "$LR_DIR" ] && [ ! -f "$LR_DIR/datalab-ocr" ]; then
        $SUDO tee "$LR_DIR/datalab-ocr" >/dev/null <<EOF
$INSTALL_DIR/logs/*.log {
    weekly
    rotate 4
    size 50M
    missingok
    notifempty
    compress
    copytruncate
}
EOF
        success "log rotation configured"
    fi
    if $UNITS_CHANGED && $DO_START; then
        $SUDO systemctl restart datalab-marker-api datalab-marker-gui
        info "Waiting for the API (up to 2 minutes)..."
        for _ in $(seq 1 24); do [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://localhost:$API_PORT/docs" 2>/dev/null || true)" = 200 ] && break; sleep 5; done
        systemctl is-active --quiet datalab-marker-api && success "API is active" || warn "Check: tail logs/datalab-marker-api.log"
    elif ! $UNITS_CHANGED; then
        info "Existing services were not restarted. To apply changes: sudo systemctl restart datalab-marker-api datalab-marker-gui"
    fi
else
    info "── Step 7: skipping systemd — run  set -a; . ./.env; set +a; .venv/bin/marker_server --port $API_PORT ──"
fi

echo ""
echo -e "${GREEN}══════════════  Setup complete  ══════════════${NC}"
IP="$(hostname -I | awk '{print $1}')"
echo -e "  API:  http://$IP:$API_PORT/docs      GUI: http://$IP:$GUI_PORT"
echo -e "  ${YELLOW}No authentication on either: restrict access (firewall / private network / --bind 127.0.0.1).${NC}"
echo -e "  Check everything:  bash verify.sh        (add --ocr for a real scan test)"
echo ""
