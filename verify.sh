#!/usr/bin/env bash
# =============================================================================
# verify.sh — health check for a datalab-OCR install.
#   bash verify.sh          read-only checks, plus one tiny text-PDF conversion (no OCR, fast)
#   bash verify.sh --ocr    ALSO a real scan test: starts the surya-vllm container if it is stopped,
#                           OCRs a generated image, then puts the container back as it was.
#                           (uses ~12 GB of GPU memory for ~2 minutes: don't run during OCR jobs)
# Exit 1 on any FAIL (WARN never fails).
# =============================================================================
set -uo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
DO_OCR=false; [ "${1:-}" = "--ocr" ] && DO_OCR=true

PASS=0; FAIL=0; WARNS=0
G='\033[0;32m'; R='\033[0;31m'; Y='\033[1;33m'; N='\033[0m'
ok()   { printf "  ${G}PASS${N}  %-34s %s\n" "$1" "${2:-}"; PASS=$((PASS+1)); }
bad()  { printf "  ${R}FAIL${N}  %-34s %s\n" "$1" "${2:-}"; FAIL=$((FAIL+1)); }
warn() { printf "  ${Y}WARN${N}  %-34s %s\n" "$1" "${2:-}"; WARNS=$((WARNS+1)); }
env_get() { grep -E "^[[:space:]]*$1=" .env 2>/dev/null | tail -1 | cut -d= -f2- | sed -E 's/\r$//'; }
code_of() { local u="$1" c; shift; c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$@" "$u" 2>/dev/null) || true; echo "${c:-000}"; }
unit_port() { systemctl cat "$1" 2>/dev/null | grep -oE -- "--(server\.)?port[ =][0-9]+" | grep -oE "[0-9]+" | head -1; }
SCRATCH="$(mktemp -d)"; trap 'rm -rf -- "$SCRATCH"' EXIT

echo "== Config =="
[ -f .env ] && ok ".env present" || bad ".env present" "run: bash install.sh"
[ -f .venv/pyvenv.cfg ] && ok ".venv/pyvenv.cfg present" || bad ".venv/pyvenv.cfg present" "venv is broken: re-run install.sh (repairs it in place)"
GPU="$(env_get VLLM_GPUS)"; GPU="${GPU:-0}"; TDEV="$(env_get TORCH_DEVICE)"
[ "$TDEV" = "cuda:$GPU" ] && ok "GPU index consistent" "VLLM_GPUS=$GPU, TORCH_DEVICE=$TDEV" || warn "GPU index consistent" "VLLM_GPUS=$GPU but TORCH_DEVICE=${TDEV:-unset}"
NGPU=$(nvidia-smi -L 2>/dev/null | wc -l); [ "$GPU" -lt "${NGPU:-0}" ] && ok "configured GPU exists" "GPU $GPU of $NGPU" || bad "configured GPU exists" "GPU $GPU not found ($NGPU GPU(s) on this machine)"

echo "== Python / GPU =="
if [ -x .venv/bin/python3.11 ]; then
  v=$(.venv/bin/python3.11 -m pip list 2>/dev/null | grep -iE "^(marker-pdf|surya-ocr) " | awk '{print $1"="$2}' | tr '\n' ' ')
  want_m=$(grep -oE "marker-pdf(\[[a-z]+\])?==[0-9.]+" requirements.txt | grep -oE "[0-9.]+$"); want_s=$(grep -oE "surya-ocr==[0-9.]+" requirements.txt | grep -oE "[0-9.]+$")
  [[ "$v" == *"marker-pdf=$want_m"* && "$v" == *"surya-ocr=$want_s"* ]] && ok "marker/surya versions" "$v" || warn "marker/surya versions" "have: ${v:-none}; pinned: marker-pdf=$want_m surya-ocr=$want_s"
  r=$(CUDA_VISIBLE_DEVICES="$GPU" .venv/bin/python3.11 -c "
import torch
try:
    x = torch.ones(8, device='cuda'); (x*2).sum().item(); print('OK', torch.__version__)
except Exception as e: print('FAIL', str(e).splitlines()[0][:110])" 2>&1 | tail -1)
  [[ "$r" == OK* ]] && ok "real GPU operation on GPU $GPU" "$r" || bad "real GPU operation on GPU $GPU" "$r"
else bad "venv python" ".venv/bin/python3.11 missing"; fi

echo "== Services =="
API_PORT="$(unit_port datalab-marker-api)"; API_PORT="${API_PORT:-8000}"; GUI_PORT="$(unit_port datalab-marker-gui)"; GUI_PORT="${GUI_PORT:-8501}"
for u in datalab-marker-api datalab-marker-gui; do systemctl is-active --quiet "$u" && ok "$u active" || bad "$u active" "sudo systemctl status $u"; done
[ "$(code_of "http://localhost:$API_PORT/docs")" = 200 ] && ok "API :$API_PORT/docs" || bad "API :$API_PORT/docs" "no answer"
[ "$(code_of "http://localhost:$GUI_PORT/")" = 200 ] && ok "GUI :$GUI_PORT" || bad "GUI :$GUI_PORT" "no answer"
open=$(ss -ltn 2>/dev/null | awk '{print $4}' | grep -cE "^(0\.0\.0\.0|\*|\[::\]):($API_PORT|$GUI_PORT)$")
[ "$open" -eq 0 ] && ok "API/GUI not public" "bound to loopback" || warn "API/GUI not public" "no authentication, yet $open port(s) listen on all interfaces: restrict with a firewall or --bind 127.0.0.1"

echo "== OCR engine (surya-vllm) =="
if docker inspect surya-vllm &>/dev/null; then
  st=$(docker inspect -f '{{.State.Status}}' surya-vllm); ok "container 'surya-vllm' exists" "state: $st (started on demand)"
  dg=$(docker inspect -f '{{range .HostConfig.DeviceRequests}}{{.DeviceIDs}}{{end}}' surya-vllm 2>/dev/null)
  [[ "$dg" == *"$GPU"* ]] && ok "container GPU matches .env" "$dg" || warn "container GPU matches .env" "container uses $dg, .env says $GPU: docker rm surya-vllm and re-run install.sh"
else warn "container 'surya-vllm' exists" "missing: scanned-document OCR cannot run (text PDFs still work). Re-run install.sh"; fi
hf="$(env_get HF_HOME)"; hf="${hf:-hf_cache}"; mb=$(du -sm "$hf/hub/models--datalab-to--surya-ocr-2" 2>/dev/null | cut -f1)
[ "${mb:-0}" -ge 1000 ] && ok "Surya models" "${mb} MB" || bad "Surya models" "${mb:-0} MB in $hf: run install.sh"

echo "== Disk / logs =="
free=$(df -Pk . | awk 'NR==2{printf "%d", $4/1048576}'); [ "${free:-0}" -ge 20 ] && ok "free disk >= 20 GB" "${free} GB" || bad "free disk >= 20 GB" "${free:-?} GB"
big=$(find logs -type f -size +200M 2>/dev/null | wc -l); [ "$big" -eq 0 ] && ok "log sizes" "none over 200 MB" || warn "log sizes" "$big log file(s) over 200 MB in logs/ (rotation: /etc/logrotate.d/datalab-ocr)"

echo "== Conversion tests =="
python3 -I - "$SCRATCH" <<'PY'
import sys
objs = [b"<< /Type /Catalog /Pages 2 0 R >>", b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>"]
st = b"BT /F1 28 Tf 72 700 Td (Quarterly Report) Tj 0 -50 Td /F1 14 Tf (Revenue grew 12 percent in 2026.) Tj ET"
objs += [b"<< /Length %d >>\nstream\n" % len(st) + st + b"\nendstream", b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"]
out = b"%PDF-1.4\n"; offs = []
for i, o in enumerate(objs, 1): offs.append(len(out)); out += b"%d 0 obj\n" % i + o + b"\nendobj\n"
x = len(out); out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objs)+1)
for o in offs: out += b"%010d 00000 n \n" % o
out += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objs)+1, x)
open(sys.argv[1] + "/t.pdf", "wb").write(out)
PY
convert() { curl -s --max-time "$2" -X POST "http://localhost:$API_PORT/marker/upload" -F "output_format=markdown" -F "file=@$1" 2>/dev/null | python3 -I -c "
import sys, json
try: d = json.loads(sys.stdin.read()); print((d.get('output') or '').replace('\n', ' ')[:160] if d.get('success') else 'ERR ' + str(d.get('error'))[:100])
except Exception: print('ERR no/invalid answer')"; }
r=$(convert "$SCRATCH/t.pdf" 120); [[ "$r" == *"Quarterly Report"* ]] && ok "text-PDF conversion" "$r" || bad "text-PDF conversion" "$r"

if $DO_OCR; then
  echo "== Real OCR test (--ocr) =="
  if ! docker inspect surya-vllm &>/dev/null; then bad "scan OCR" "no surya-vllm container"
  else
    was=$(docker inspect -f '{{.State.Status}}' surya-vllm)
    [ "$was" = running ] || { docker start surya-vllm >/dev/null 2>&1 || bad "start surya-vllm" "docker start failed"; }
    ready=false; for _ in $(seq 1 72); do [ "$(code_of http://127.0.0.1:8011/v1/models)" = 200 ] && { ready=true; break; }; sleep 5; done
    if $ready; then
      .venv/bin/python3.11 -I - "$SCRATCH" <<'PY'
import sys
from PIL import Image, ImageDraw, ImageFont
img = Image.new("RGB", (1200, 400), "white"); d = ImageDraw.Draw(img)
try: f = ImageFont.truetype("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", 48)
except Exception: f = ImageFont.load_default()
d.text((60, 90), "Invoice 2026-114", fill="black", font=f); d.text((60, 190), "Total amount due: 4,250 rupees", fill="black", font=f)
img.save(sys.argv[1] + "/s.png")
PY
      r=$(convert "$SCRATCH/s.png" 240); [[ "$r" == *"Invoice"* && "$r" == *"4,250"* ]] && ok "scanned-image OCR" "$r" || bad "scanned-image OCR" "${r:-empty output (silent failure)}"
    else bad "surya-vllm ready" "did not become healthy in 6 min: docker logs surya-vllm"; fi
    [ "$was" = running ] || { docker stop surya-vllm >/dev/null 2>&1; ok "container restored" "back to '$was'"; }
  fi
else
  warn "scanned-image OCR" "not tested (run: bash verify.sh --ocr). NOTE: with the container stopped the API answers success:true with EMPTY text for scans"
fi

echo
printf "Result: ${G}%d PASS${N}, ${R}%d FAIL${N}, ${Y}%d WARN${N}\n" "$PASS" "$FAIL" "$WARNS"
[ "$FAIL" -eq 0 ]
