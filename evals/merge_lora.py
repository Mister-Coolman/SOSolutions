#!/usr/bin/env python3
"""Merge a Qwen3-1.7B LoRA adapter into a standalone FP16 Hugging Face checkpoint.

The resulting directory can be evaluated in 4-bit (--load-in-4bit) on Linux and
converted to 4-bit MLX on Apple Silicon via:
    mlx_lm.convert --hf-path .verification/qwen3-1.7b-sos-merged -q --q-bits 4 \
        --mlx-path .verification/qwen3-1.7b-sos-mlx-4bit
"""
from __future__ import annotations

import argparse
import json
import time
from pathlib import Path

import torch
from peft import PeftModel
from transformers import AutoModelForCausalLM, AutoTokenizer


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--model", default="Qwen/Qwen3-1.7B")
    p.add_argument("--adapter", type=Path, required=True)
    p.add_argument("--out-dir", type=Path, required=True)
    args = p.parse_args()

    t0 = time.time()
    tokenizer = AutoTokenizer.from_pretrained(args.model)
    base = AutoModelForCausalLM.from_pretrained(
        args.model,
        dtype=torch.float16,
        device_map={"": 0} if torch.cuda.is_available() else "cpu",
        low_cpu_mem_usage=True,
    )
    merged = PeftModel.from_pretrained(base, str(args.adapter)).merge_and_unload()
    args.out_dir.mkdir(parents=True, exist_ok=True)
    merged.save_pretrained(args.out_dir, safe_serialization=True)
    tokenizer.save_pretrained(args.out_dir)

    # Ensure top-level rope_theta exists in config.json for mlx-lm / mlx-swift compatibility
    # (transformers >=5 writes it nested under rope_parameters).
    cfg_path = args.out_dir / "config.json"
    if cfg_path.exists():
        cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
        if "rope_theta" not in cfg:
            cfg["rope_theta"] = (cfg.get("rope_parameters") or {}).get("rope_theta", 1000000)
            cfg_path.write_text(json.dumps(cfg, indent=2) + "\n", encoding="utf-8")

    print(f"Merged checkpoint saved to {args.out_dir} in {time.time() - t0:.1f}s")


if __name__ == "__main__":
    main()
