#!/usr/bin/env python3
"""Train a LoRA SFT adapter on Qwen/Qwen3-1.7B for 911 text simplification.

Uses assistant-only loss masking with enable_thinking=False so the fine-tuned
model learns direct, plain-English 911 rewrites with a compact ~60-token system
prompt.

Usage:
    /home/ubuntu/.eval-venv/bin/python evals/train_lora.py \
        --data evals/sft_train.jsonl \
        --out-dir .verification/qwen3-1.7b-sos-lora
"""
from __future__ import annotations

import argparse
import json
import math
import random
import time
from pathlib import Path

import torch
from peft import LoraConfig, get_peft_model
from transformers import AutoModelForCausalLM, AutoTokenizer, get_cosine_schedule_with_warmup

EVALS_DIR = Path(__file__).resolve().parent
REPO_ROOT = EVALS_DIR.parent


def prepare_examples(tokenizer, data_path: Path) -> list[dict[str, list[int]]]:
    examples = []
    for line in data_path.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        row = json.loads(line)
        msgs = row["messages"]
        prompt_str = tokenizer.apply_chat_template(
            msgs[:2],
            tokenize=False,
            add_generation_prompt=True,
            enable_thinking=False,
        )
        full_str = tokenizer.apply_chat_template(
            msgs,
            tokenize=False,
            add_generation_prompt=False,
            enable_thinking=False,
        )
        prompt_ids = tokenizer.encode(prompt_str, add_special_tokens=False)
        full_ids = tokenizer.encode(full_str, add_special_tokens=False)
        assert full_ids[: len(prompt_ids)] == prompt_ids, "Prompt prefix mismatch in chat template"
        labels = [-100] * len(prompt_ids) + full_ids[len(prompt_ids) :]
        examples.append({"input_ids": full_ids, "labels": labels})
    return examples


def collate(batch: list[dict[str, list[int]]], pad_id: int) -> dict[str, torch.Tensor]:
    max_len = max(len(x["input_ids"]) for x in batch)
    input_ids, attention_mask, labels = [], [], []
    for x in batch:
        pad = max_len - len(x["input_ids"])
        input_ids.append(x["input_ids"] + [pad_id] * pad)
        attention_mask.append([1] * len(x["input_ids"]) + [0] * pad)
        labels.append(x["labels"] + [-100] * pad)
    return {
        "input_ids": torch.tensor(input_ids, dtype=torch.long),
        "attention_mask": torch.tensor(attention_mask, dtype=torch.long),
        "labels": torch.tensor(labels, dtype=torch.long),
    }


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--model", default="Qwen/Qwen3-1.7B")
    p.add_argument("--data", type=Path, default=EVALS_DIR / "sft_train.jsonl")
    p.add_argument("--out-dir", type=Path, default=REPO_ROOT / ".verification" / "qwen3-1.7b-sos-lora")
    p.add_argument("--epochs", type=int, default=3)
    p.add_argument("--micro-batch-size", type=int, default=2)
    p.add_argument("--grad-accum", type=int, default=4)
    p.add_argument("--lr", type=float, default=2e-4)
    p.add_argument("--lora-r", type=int, default=16)
    p.add_argument("--lora-alpha", type=int, default=32)
    p.add_argument("--seed", type=int, default=42)
    args = p.parse_args()

    random.seed(args.seed)
    torch.manual_seed(args.seed)
    torch.cuda.manual_seed_all(args.seed)

    t0 = time.time()
    print(f"Loading {args.model}...", flush=True)
    tokenizer = AutoTokenizer.from_pretrained(args.model)
    if tokenizer.pad_token_id is None:
        tokenizer.pad_token_id = tokenizer.eos_token_id

    examples = prepare_examples(tokenizer, args.data)
    max_seq = max(len(e["input_ids"]) for e in examples)
    print(f"Prepared {len(examples)} SFT examples (max_seq={max_seq} tokens)", flush=True)

    model = AutoModelForCausalLM.from_pretrained(
        args.model,
        dtype=torch.float16,
        device_map="auto",
    )
    model.config.use_cache = False
    model.gradient_checkpointing_enable()

    lora_cfg = LoraConfig(
        r=args.lora_r,
        lora_alpha=args.lora_alpha,
        lora_dropout=0.05,
        bias="none",
        task_type="CAUSAL_LM",
        target_modules=["q_proj", "k_proj", "v_proj", "o_proj", "gate_proj", "up_proj", "down_proj"],
    )
    model = get_peft_model(model, lora_cfg)
    model.print_trainable_parameters()

    steps_per_epoch = math.ceil(len(examples) / (args.micro_batch_size * args.grad_accum))
    total_steps = steps_per_epoch * args.epochs
    warmup_steps = max(1, int(total_steps * 0.1))

    optimizer = torch.optim.AdamW(
        [param for param in model.parameters() if param.requires_grad],
        lr=args.lr,
        weight_decay=0.01,
    )
    scheduler = get_cosine_schedule_with_warmup(optimizer, warmup_steps, total_steps)
    scaler = torch.amp.GradScaler("cuda")

    model.train()
    global_step = 0
    train_start = time.time()
    for epoch in range(1, args.epochs + 1):
        random.shuffle(examples)
        running_loss = 0.0
        micro_count = 0
        optimizer.zero_grad(set_to_none=True)

        total_micros = math.ceil(len(examples) / args.micro_batch_size)
        for micro_idx, i in enumerate(range(0, len(examples), args.micro_batch_size)):
            window_start = (micro_idx // args.grad_accum) * args.grad_accum
            window_size = min(args.grad_accum, total_micros - window_start)
            batch = collate(examples[i : i + args.micro_batch_size], tokenizer.pad_token_id)
            batch = {k: v.to(model.device) for k, v in batch.items()}
            with torch.amp.autocast("cuda", dtype=torch.float16):
                loss = model(**batch).loss / window_size
            scaler.scale(loss).backward()
            running_loss += loss.item() * window_size
            micro_count += 1

            is_last = (i + args.micro_batch_size) >= len(examples)
            if micro_count % args.grad_accum == 0 or is_last:
                scaler.unscale_(optimizer)
                torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
                scaler.step(optimizer)
                scaler.update()
                scheduler.step()
                optimizer.zero_grad(set_to_none=True)
                global_step += 1

        avg_loss = running_loss / max(1, micro_count)
        elapsed = time.time() - train_start
        print(
            f"Epoch {epoch}/{args.epochs} | step {global_step}/{total_steps} "
            f"| avg_loss={avg_loss:.4f} | lr={scheduler.get_last_lr()[0]:.2e} | {elapsed:.1f}s",
            flush=True,
        )

    args.out_dir.mkdir(parents=True, exist_ok=True)
    model.save_pretrained(args.out_dir)
    tokenizer.save_pretrained(args.out_dir)
    print(f"Saved LoRA adapter to {args.out_dir} in {time.time() - t0:.1f}s total", flush=True)


if __name__ == "__main__":
    main()
