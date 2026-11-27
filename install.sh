#!/usr/bin/env bash
# =============================================================================
#  datalab-OCR — One-Click Installer for a self-hosted Datalab Marker OCR server
#
#    git clone <this repo> datalab-OCR && cd datalab-OCR && bash install.sh
#
#  What you get:
#    * a gateway on :8000 (API key, uploads only) that starts OCR on demand and stops it when idle
#    * Marker API (:8001) and web GUI (:8501), both reachable from this server only
#    * a `surya-vllm` Docker container (vLLM serving the Surya OCR model, :8011, this server only)
#  Marker runs as the user `datalab` (no Docker, no sudo). The gateway runs as `datalab-gw`,
#  which is in the docker group (that is effectively root) so it can start and stop OCR.
#  Run with sudo/as root, from a folder those users can read, for example /opt/datalab-OCR.
#
#  Options:
#    --gpu N             GPU index for OCR (default: 0)
#    --gpu-type TYPE     vLLM tuning profile: 4090 | 5090 | 3090 | l4 | a10 | l40s | a100 | h100 ... (default 4090)
#    --api-port PORT     gateway port (default 8000)         --gui-port PORT   web GUI port (default 8501)
#    --bind ADDR         gateway listen address (default 127.0.0.1; Marker and the GUI are always local)
#    --skip-models       do not pre-download the Surya models (~1.5 GB; they download on first use)
#    --skip-image        do not pull/create the vLLM Docker image/container (23 GB image)
#    --no-service        do not install systemd units (run `.venv/bin/marker_server` yourself)
#    --force-service     replace existing, different systemd units (old ones are backed up)
#    --no-start          install everything but do not start the services
#    --help
#
#  Safe to re-run: an existing .env, venv, model cache, Docker container or systemd unit is never
#  overwritten or deleted. NOTE: Marker and the GUI have NO authentication and stay local. Only the
#  gateway (which requires the API key) is meant to be reached from outside.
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
APP_USER=datalab; GW_USER=datalab-gw

# Known-good versions (from the working server, 2026-11)
TORCH_INDEX="${TORCH_INDEX:-https://download.pytorch.org/whl/cu129}"
TORCH_PKGS=(${TORCH_PKGS:-torch==2.8.0 torchvision==0.23.0})
VLLM_IMAGE="${VLLM_DOCKER_IMAGE:-vllm/vllm-openai:v0.20.1}"
SURYA_MODEL="${SURYA_MODEL_CHECKPOINT:-datalab-to/surya-ocr-2}"
MODEL_REPOS=(datalab-to/surya-ocr-2 datalab-to/surya_layout2)
MODEL_MIN_BYTES="${MODEL_MIN_BYTES:-1000000000}"   # surya-ocr-2 alone is ~1.3 GB

ARG_GPU=""; GPU_TYPE="4090"; API_PORT=8000; GUI_PORT=8501; MARKER_PORT=8001; BIND="127.0.0.1"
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
        -h|--help)       sed -n '2,33p' "$0"; exit 0 ;;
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
    command -v nvidia-container-runtime-hook &>/dev/null || error "nvidia-container-toolkit is not installed: the OCR container cannot use the GPU. Install it, restart Docker and re-run."
fi
NGPU=0; command -v nvidia-smi &>/dev/null && NGPU=$(nvidia-smi -L 2>/dev/null | wc -l)
[ "$NGPU" -gt 0 ] || warn "nvidia-smi found no GPU: OCR needs one."
OCR_GPU="${ARG_GPU:-0}"
[[ "$OCR_GPU" =~ ^[0-9]+$ ]] || error "--gpu must be a number, got '$OCR_GPU'"
[ "$NGPU" -eq 0 ] || [ "$OCR_GPU" -lt "$NGPU" ] || error "--gpu $OCR_GPU does not exist (this machine has $NGPU GPU(s): 0..$((NGPU-1)))"
success "GPUs: $NGPU | OCR will use GPU $OCR_GPU (profile $GPU_TYPE)"
if $INSTALL_SERVICE; then
    [ "$(id -u)" -eq 0 ] || error "Run with sudo (service users are created), or use --no-service."
    id "$APP_USER" &>/dev/null || useradd --system --user-group --no-create-home --home-dir "$INSTALL_DIR/home" --shell /usr/sbin/nologin "$APP_USER"
    id "$GW_USER"  &>/dev/null || useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$GW_USER"
    runuser -u "$APP_USER" -- test -r "$INSTALL_DIR/requirements.txt" \
        || error "User $APP_USER cannot read $INSTALL_DIR. Put the repo somewhere like /opt/datalab-OCR and run it there."
    # Python must be somewhere the service users can read, not inside a home folder
    export UV_PYTHON_INSTALL_DIR="${UV_PYTHON_INSTALL_DIR:-/opt/uv-python}" UV_PYTHON_PREFERENCE=only-managed
fi
# System libraries for Office/HTML/EPUB conversion (WeasyPrint)
SYS_PKGS=(libpango-1.0-0 libpangoft2-1.0-0 libharfbuzz0b libgl1 libglib2.0-0 fonts-dejavu-core)
MISSING=()
for pkg in "${SYS_PKGS[@]}"; do dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null | grep -qx installed || MISSING+=("$pkg"); done
if [ "${#MISSING[@]}" -gt 0 ]; then
    info "Installing system libraries: ${MISSING[*]}"
    $SUDO apt-get update -qq && $SUDO env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get install -y -qq "${MISSING[@]}"
fi

# ── Step 2: Python 3.11 ──────────────────────────────────────────────────────
info "── Step 2: Python 3.11 ──"
if $INSTALL_SERVICE; then PYTHON311=""; else PYTHON311="$(command -v python3.11 2>/dev/null || true)"; fi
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
# requirements.lock.txt holds every version of the working server. Used as constraints, it stops
# unpinned dependencies from drifting or replacing PyTorch with a build for another CUDA version.
"$VENV_PYTHON" -m pip install -r "$INSTALL_DIR/requirements.txt" -c "$INSTALL_DIR/requirements.lock.txt" \
    --extra-index-url "$TORCH_INDEX" --quiet
"$VENV_PYTHON" -c "import torch,sys; sys.exit(0 if torch.__version__ == '2.8.0+cu129' else 1)" 2>/dev/null \
    || [ -n "${TORCH_ALLOW_OTHER:-}" ] || error "PyTorch is not 2.8.0+cu129 after installing the requirements"
success "Packages installed"

# ── Step 4: .env (created only when missing) ─────────────────────────────────
info "── Step 4: .env ──"
mkdir -p "$INSTALL_DIR/logs" "$INSTALL_DIR/output" "$INSTALL_DIR/models" "$HF_CACHE" "$INSTALL_DIR/apps/api/uploads"
if [ -f "$INSTALL_DIR/.env" ]; then
    success ".env already exists — kept as is"
else
    ( umask 077; cat > "$INSTALL_DIR/.env" <<EOF
# datalab-OCR — created by install.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ). Contains the API key: never commit.
DATALAB_API_KEY=$(openssl rand -hex 24)
DATALAB_MAX_UPLOAD_MB=100
MARKER_INTERNAL_URL=http://127.0.0.1:$MARKER_PORT
# OCR is stopped after this many idle seconds (0 = never)
OCR_IDLE_STOP_SECONDS=300
# Free GPU memory required to start OCR = fraction x total + this many GB
OCR_EXTRA_FREE_GB=2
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
    success ".env created (mode 600)"
fi
env_get() { grep -E "^$1=" "$INSTALL_DIR/.env" 2>/dev/null | tail -1 | cut -d= -f2- | sed -E 's/\r$//'; }
[ -n "$(env_get DATALAB_API_KEY)" ] || error ".env has no DATALAB_API_KEY. Add one: DATALAB_API_KEY=$(openssl rand -hex 24)"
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
    MEM_FRACTION="$(env_get VLLM_GPU_MEMORY_UTILIZATION)"; MEM_FRACTION="${MEM_FRACTION:-0.5}"
    DTYPE="$(env_get VLLM_DTYPE)"; DTYPE="${DTYPE:-bfloat16}"
    if docker inspect surya-vllm &>/dev/null; then
        success "Container 'surya-vllm' already exists — kept as is (to apply new GPU settings: docker rm surya-vllm, then re-run)"
    else
        # Published on 127.0.0.1 only: the engine has no authentication
        docker create --name surya-vllm --gpus "device=$OCR_GPU" -p 127.0.0.1:8011:8000 \
            -v "$HF_CACHE:/root/.cache/huggingface" "$VLLM_IMAGE" \
            --model "$SURYA_MODEL" --no-enforce-eager --max-num-seqs 32 --dtype "$DTYPE" \
            --max-model-len 18000 --max-num-batched-tokens 8192 --gpu-memory-utilization "$MEM_FRACTION" \
            --enable-prefix-caching --mm-processor-kwargs '{"min_pixels": 3136, "max_pixels": 6291456}' \
            --served-model-name "$SURYA_MODEL" >/dev/null
        success "Container 'surya-vllm' created on GPU $OCR_GPU, memory fraction $MEM_FRACTION (stopped; started on demand)"
    fi
fi

# ── Step 7: systemd units ────────────────────────────────────────────────────
UNITS_CHANGED=false
write_unit() { # write_unit <name> <description> <workdir> <execstart> <user> [extra [Service] line]
    local name=$1 desc=$2 wd=$3 exec=$4 user=$5 extra=${6:-} file="${UNIT_DIR:-/etc/systemd/system}/$1.service" tmp; tmp="$(mktemp)"
    cat > "$tmp" <<EOF
[Unit]
Description=$desc
Documentation=https://github.com/datalab-to/marker
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$user
NoNewPrivileges=true
PrivateTmp=true
$extra
WorkingDirectory=$wd
EnvironmentFile=$INSTALL_DIR/.env
Environment=HOME=$INSTALL_DIR/home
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
    mkdir -p "$INSTALL_DIR/apps/gui" "$INSTALL_DIR/home"
    # Marker may write only to its own data folders; code and .env stay owned by root
    chown -R "$APP_USER:$APP_USER" "$INSTALL_DIR/home" "$INSTALL_DIR/apps" "$INSTALL_DIR/output" "$INSTALL_DIR/models" "$HF_CACHE"
    chmod 600 "$INSTALL_DIR/.env"
    # Marker downloads a font into its package folder the first time it needs it
    FONT_DIR="$("$VENV_PYTHON" -c 'import surya,os; print(os.path.join(os.path.dirname(os.path.dirname(surya.__file__)), "static"))')"
    mkdir -p "$FONT_DIR" && chown -R "$APP_USER:$APP_USER" "$FONT_DIR"
    write_unit datalab-marker-api "Marker OCR API (this server only)" "$INSTALL_DIR/apps/api" "$VENV_DIR/bin/marker_server --host 127.0.0.1 --port $MARKER_PORT" "$APP_USER"
    write_unit datalab-marker-gui "Marker OCR WebUI (this server only)" "$INSTALL_DIR/apps/gui" "$VENV_DIR/bin/marker_gui" "$APP_USER" \
        "$(printf 'Environment=STREAMLIT_SERVER_ADDRESS=127.0.0.1\nEnvironment=STREAMLIT_SERVER_PORT=%s\nEnvironment=STREAMLIT_SERVER_HEADLESS=true' "$GUI_PORT")"
    write_unit datalab-ocr-gateway "datalab-OCR gateway (API key, starts/stops OCR)" "$INSTALL_DIR" "$VENV_DIR/bin/uvicorn gateway:app --host $BIND --port $API_PORT" "$GW_USER" "SupplementaryGroups=docker"
    $SUDO systemctl daemon-reload
    $SUDO systemctl enable datalab-marker-api datalab-marker-gui datalab-ocr-gateway >/dev/null 2>&1 || true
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
        $SUDO systemctl restart datalab-marker-api datalab-marker-gui datalab-ocr-gateway
        info "Waiting for the API (up to 5 minutes: models download on the first start)..."
        UP=false
        for _ in $(seq 1 60); do curl -s --max-time 5 "http://127.0.0.1:$API_PORT/health" 2>/dev/null | grep -q '"marker":true' && { UP=true; break; }; sleep 5; done
        $UP && success "Gateway and Marker are up" || warn "Not ready yet. Check: tail logs/datalab-marker-api.log logs/datalab-ocr-gateway.log"
    elif ! $UNITS_CHANGED; then
        info "Existing services were not restarted. To apply changes: sudo systemctl restart datalab-marker-api datalab-marker-gui datalab-ocr-gateway"
    fi
else
    info "── Step 7: skipping systemd — run  set -a; . ./.env; set +a; .venv/bin/marker_server --port $API_PORT ──"
fi

echo ""
echo -e "${GREEN}══════════════  Setup complete  ══════════════${NC}"
echo -e "  Gateway (use this):  http://$BIND:$API_PORT/docs    API key: DATALAB_API_KEY in .env"
echo -e "  Web GUI (local):     http://127.0.0.1:$GUI_PORT       (scans need OCR running: POST /ocr/start)"
echo -e "  Check everything:    sudo bash verify.sh        (add --ocr for a real scan test)"
echo ""
