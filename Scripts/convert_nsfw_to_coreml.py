#!/usr/bin/env python3
"""Optional one-time helper to convert downloaded local NSFW models into Apple Core ML (.mlpackage).

Usage (with uv):
  uv run --with coremltools --with onnx --with torch --with timm --with transformers \
    python3 Scripts/convert_nsfw_to_coreml.py <nudenet-320n|nudenet-640m|falconsai-nsfw|marqo-nsfw-384>

Reads from and writes into ~/Library/Application Support/local.hanser.ifinder/Models/<id>/
so iFinder runs the model natively on Apple Silicon Neural Engine / GPU with zero Python at runtime.
"""
from __future__ import annotations

import sys
from pathlib import Path

MODELS_ROOT = Path.home() / "Library/Application Support/local.hanser.ifinder/Models"


def convert_nudenet(folder: Path, filename: str, input_size: int) -> None:
    import coremltools as ct
    import onnx

    onnx_path = folder / filename
    if not onnx_path.exists():
        raise FileNotFoundError(f"Missing {onnx_path}. Click Download in iFinder first.")
    model = onnx.load(str(onnx_path))
    mlmodel = ct.converters.onnx.convert(model) if hasattr(ct.converters, "onnx") else None
    if mlmodel is None:
        raise RuntimeError(
            "This coremltools version dropped direct ONNX conversion; export the YOLOv8 NudeNet "
            "weights via ultralytics: model.export(format='coreml', imgsz="
            f"{input_size}) and place the resulting .mlpackage in {folder}"
        )
    out = folder / f"{Path(filename).stem}.mlpackage"
    mlmodel.save(str(out))
    print(f"Saved {out}")


def convert_falconsai(folder: Path) -> None:
    import coremltools as ct
    import torch
    from transformers import AutoModelForImageClassification

    model = AutoModelForImageClassification.from_pretrained("Falconsai/nsfw_image_detection").eval()
    example = torch.randn(1, 3, 224, 224)
    traced = torch.jit.trace(model, example, strict=False)
    mlmodel = ct.convert(
        traced,
        inputs=[ct.ImageType(name="pixel_values", shape=example.shape, scale=1 / 127.5, bias=[-1, -1, -1])],
        classifier_config=ct.ClassifierConfig(list(model.config.id2label.values())),
        compute_precision=ct.precision.FLOAT16,
    )
    out = folder / "falconsai-nsfw.mlpackage"
    mlmodel.save(str(out))
    print(f"Saved {out}")


def convert_marqo(folder: Path) -> None:
    import coremltools as ct
    import timm
    import torch
    from safetensors.torch import load_file

    weights = folder / "model.safetensors"
    if not weights.exists():
        raise FileNotFoundError(f"Missing {weights}. Click Download in iFinder first.")
    model = timm.create_model("hf_hub:Marqo/nsfw-image-detection-384", pretrained=False)
    model.load_state_dict(load_file(str(weights)))
    model.eval()
    example = torch.randn(1, 3, 384, 384)
    traced = torch.jit.trace(model, example)
    mlmodel = ct.convert(
        traced,
        inputs=[ct.ImageType(name="image", shape=example.shape, scale=1 / 127.5, bias=[-1, -1, -1])],
        classifier_config=ct.ClassifierConfig(["SFW", "NSFW"]),
        compute_precision=ct.precision.FLOAT16,
    )
    out = folder / "marqo-nsfw-384.mlpackage"
    mlmodel.save(str(out))
    print(f"Saved {out}")


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__)
        return 1
    model_id = sys.argv[1]
    folder = MODELS_ROOT / model_id
    folder.mkdir(parents=True, exist_ok=True)
    if model_id == "nudenet-320n":
        convert_nudenet(folder, "320n.onnx", 320)
    elif model_id == "nudenet-640m":
        convert_nudenet(folder, "640m.onnx", 640)
    elif model_id == "falconsai-nsfw":
        convert_falconsai(folder)
    elif model_id == "marqo-nsfw-384":
        convert_marqo(folder)
    else:
        print(f"Unknown model id: {model_id}")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
