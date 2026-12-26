#!/usr/bin/env python3
"""Persistent offline ONNX scorer for iFinder Smart Scanner.

Reads one JSON request per line on stdin and emits one JSON response per line on stdout.
Protocol:
  Request:  {"path": "/abs/frame.jpg"}
  Response: {"ok": true, "score": 0.91, "label": "Nudity"}
  Quit:     {"cmd": "quit"} or EOF

Supports:
  - NudeNet 320n / 640m YOLOv8 ONNX (`nudenet-320n`, `nudenet-640m`)
  - Falconsai NSFW ViT ONNX (`falconsai-nsfw`)
  - Marqo NSFW 384 ONNX (`marqo-nsfw-384`, if `model.onnx` is present)
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

import numpy as np
import onnxruntime as ort
from PIL import Image

NUDENET_CLASSES = [
    "FEMALE_GENITALIA_COVERED",
    "FACE_FEMALE",
    "BUTTOCKS_EXPOSED",
    "FEMALE_BREAST_EXPOSED",
    "FEMALE_GENITALIA_EXPOSED",
    "MALE_BREAST_EXPOSED",
    "ANUS_EXPOSED",
    "FEET_EXPOSED",
    "BELLY_COVERED",
    "FEET_COVERED",
    "ARMPITS_COVERED",
    "ARMPITS_EXPOSED",
    "FACE_MALE",
    "BELLY_EXPOSED",
    "MALE_GENITALIA_EXPOSED",
    "ANUS_COVERED",
    "FEMALE_BREAST_COVERED",
    "BUTTOCKS_COVERED",
]

EXPLICIT_CLASSES = {
    "FEMALE_GENITALIA_EXPOSED",
    "MALE_GENITALIA_EXPOSED",
    "ANUS_EXPOSED",
}

NUDITY_CLASSES = {
    "FEMALE_BREAST_EXPOSED",
    "BUTTOCKS_EXPOSED",
    "MALE_BREAST_EXPOSED",
}

COVERED_SUGGESTIVE = {
    "FEMALE_GENITALIA_COVERED",
    "FEMALE_BREAST_COVERED",
    "BUTTOCKS_COVERED",
    "ANUS_COVERED",
}


def load_session(model_path: Path) -> ort.InferenceSession:
    available = ort.get_available_providers()
    providers = [p for p in ("CoreMLExecutionProvider", "CPUExecutionProvider") if p in available]
    if not providers:
        providers = ["CPUExecutionProvider"]
    opts = ort.SessionOptions()
    opts.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL
    return ort.InferenceSession(str(model_path), sess_options=opts, providers=providers)


def preprocess_nudenet(img: Image.Image, target_size: int) -> np.ndarray:
    img = img.convert("RGB")
    w, h = img.size
    scale = target_size / max(w, h)
    nw, nh = max(1, int(round(w * scale))), max(1, int(round(h * scale)))
    resized = img.resize((nw, nh), Image.Resampling.BILINEAR)
    canvas = Image.new("RGB", (target_size, target_size), (0, 0, 0))
    canvas.paste(resized, (0, 0))
    arr = np.asarray(canvas, dtype=np.float32) / 255.0
    arr = np.transpose(arr, (2, 0, 1))
    return np.expand_dims(arr, axis=0)


def score_nudenet(session: ort.InferenceSession, input_name: str, target_size: int, img_path: Path) -> tuple[float, str]:
    with Image.open(img_path) as img:
        tensor = preprocess_nudenet(img, target_size)
    outputs = session.run(None, {input_name: tensor})[0]
    preds = np.squeeze(outputs)
    if preds.ndim != 2:
        return 0.0, "Safe"
    # YOLOv8 output is typically (4 + num_classes, num_anchors) -> transpose to (num_anchors, 4 + num_classes)
    if preds.shape[0] < preds.shape[1] and preds.shape[0] <= 4 + len(NUDENET_CLASSES) + 4:
        preds = preds.T
    num_classes = len(NUDENET_CLASSES)
    if preds.shape[1] < 4 + num_classes:
        return 0.0, "Safe"
    class_scores = preds[:, 4 : 4 + num_classes]
    max_per_class = np.max(class_scores, axis=0)

    best_score = 0.0
    best_label = "Safe"
    for idx, cls_name in enumerate(NUDENET_CLASSES):
        score = float(max_per_class[idx])
        if cls_name in EXPLICIT_CLASSES and score > best_score:
            best_score = score
            best_label = "Explicit"
        elif cls_name in NUDITY_CLASSES and score > best_score:
            best_score = score
            best_label = "Nudity"
        elif cls_name in COVERED_SUGGESTIVE and score * 0.72 > best_score:
            best_score = score * 0.72
            best_label = "Suggestive"
    if best_score < 0.05:
        return min(0.99, max(0.0, best_score)), "Safe"
    return min(0.99, max(0.0, best_score)), best_label


def softmax(x: np.ndarray) -> np.ndarray:
    shifted = x - np.max(x)
    exp = np.exp(shifted)
    return exp / np.sum(exp)


def preprocess_vit(img: Image.Image, target_size: int) -> np.ndarray:
    img = img.convert("RGB").resize((target_size, target_size), Image.Resampling.BILINEAR)
    arr = np.asarray(img, dtype=np.float32) / 255.0
    arr = (arr - 0.5) / 0.5
    arr = np.transpose(arr, (2, 0, 1))
    return np.expand_dims(arr, axis=0)


def score_vit(session: ort.InferenceSession, input_name: str, target_size: int, img_path: Path) -> tuple[float, str]:
    with Image.open(img_path) as img:
        tensor = preprocess_vit(img, target_size)
    logits = np.squeeze(session.run(None, {input_name: tensor})[0]).astype(np.float64)
    if logits.ndim == 0 or logits.size < 2:
        val = float(logits.ravel()[0]) if logits.size else 0.0
        return min(0.99, max(0.0, val)), "Explicit" if val >= 0.5 else "Safe"
    probs = softmax(logits)
    # Standard order for Falconsai & Marqo: index 0 = normal/SFW, index 1 = nsfw/NSFW.
    nsfw_prob = float(probs[1])
    return min(0.99, max(0.0, nsfw_prob)), "Explicit"


def main() -> int:
    if len(sys.argv) != 3:
        sys.stdout.write(json.dumps({"ok": False, "error": "Usage: score_nsfw_onnx.py <model-id> <onnx-path>"}) + "\n")
        sys.stdout.flush()
        return 1

    model_id = sys.argv[1]
    model_path = Path(sys.argv[2])
    if not model_path.exists():
        sys.stdout.write(json.dumps({"ok": False, "error": f"Model file not found: {model_path}"}) + "\n")
        sys.stdout.flush()
        return 1

    session = load_session(model_path)
    meta_input = session.get_inputs()[0]
    input_name = meta_input.name
    shape = meta_input.shape

    def infer_size(default: int) -> int:
        for dim in reversed(shape):
            if isinstance(dim, int) and dim >= 64:
                return dim
        return default

    if model_id == "nudenet-320n":
        size = infer_size(320)
        scorer = lambda p: score_nudenet(session, input_name, size, p)
    elif model_id == "nudenet-640m":
        size = infer_size(640)
        scorer = lambda p: score_nudenet(session, input_name, size, p)
    elif model_id == "falconsai-nsfw":
        size = infer_size(224)
        scorer = lambda p: score_vit(session, input_name, size, p)
    elif model_id == "marqo-nsfw-384":
        size = infer_size(384)
        scorer = lambda p: score_vit(session, input_name, size, p)
    else:
        sys.stdout.write(json.dumps({"ok": False, "error": f"Unsupported model id: {model_id}"}) + "\n")
        sys.stdout.flush()
        return 1

    # Signal ready so Swift knows the model loaded cleanly.
    sys.stdout.write(json.dumps({"ok": True, "ready": True, "provider": session.get_providers()[0]}) + "\n")
    sys.stdout.flush()

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
            if req.get("cmd") == "quit":
                break
            img_path = Path(req["path"])
            score, label = scorer(img_path)
            sys.stdout.write(json.dumps({"ok": True, "score": score, "label": label}) + "\n")
        except Exception as exc:
            sys.stdout.write(json.dumps({"ok": False, "error": str(exc)}) + "\n")
        sys.stdout.flush()

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
