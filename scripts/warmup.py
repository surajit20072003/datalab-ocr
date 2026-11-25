import os
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
os.chdir(ROOT)

from surya.inference import SuryaInferenceManager
from surya.recognition import RecognitionPredictor
from surya.layout import LayoutPredictor

from marker.models import create_model_dict

print("== marker/surya warmup ==", flush=True)
print("torch cuda:", __import__("torch").cuda.is_available(), flush=True)

t0 = time.time()
print("Loading marker model dict (downloads small models)...", flush=True)
models = create_model_dict()
print("model dict loaded in", round(time.time() - t0, 1), "s", flush=True)

print("Creating Surya inference manager (spawns vLLM container on first use)...", flush=True)
manager = SuryaInferenceManager()
print("inference manager ready", flush=True)

from surya.input.load import load_pdf  # noqa: E402
pdf_path = str(ROOT / "data/samples/switch_transformers.pdf")
print("Rendering first page of sample PDF...", flush=True)
images, _names = load_pdf(pdf_path, page_range=[0], dpi=96)
img = images[0]

t0 = time.time()
print("Running recognition (VLM OCR) on page...", flush=True)
rec = RecognitionPredictor(manager)
res = rec([img])
print("recognition done in", round(time.time() - t0, 1), "s, blocks:", len(res[0].blocks), flush=True)
sample = res[0].blocks[0].html[:200] if res[0].blocks else "NO BLOCKS"
print("sample html:", sample, flush=True)

t0 = time.time()
print("Running layout (VLM) on page...", flush=True)
lay = LayoutPredictor(manager)
lres = lay([img])
print("layout done in", round(time.time() - t0, 1), "s, boxes:", len(lres[0].bboxes), flush=True)

print("WARMUP OK", flush=True)
