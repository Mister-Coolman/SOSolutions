#!/usr/bin/env python3
"""Run Direct Preference Optimization (DPO) on top of a Qwen3-1.7B LoRA SFT adapter.

Uses peft's `model.disable_adapter()` to obtain reference log-probabilities without
loading a second copy of the 1.7B model, fitting easily on a single 15 GiB T4 GPU.
Optionally merges and saves the final FP16 Hugging Face checkpoint (--save-merged-dir)
ready for 4-bit quantization eval and `mlx_lm.convert -q --q-bits 4`.

Usage:
    /home/ubuntu/.eval-venv/bin/python evals/train_dpo.py \
        --sft-adapter .verification/qwen3-1.7b-sos-multitask-sft \
        --data evals/dpo_train.jsonl \
        --out-dir .verification/qwen3-1.7b-sos-multitask-dpo \
        --save-merged-dir .verification/qwen3-1.7b-sos-merged
"""
from __future__ import annotations

import argparse
import json
import math
import random
import time
from pathlib import Path

import torch
import torch.nn.functional as F
from peft import PeftModel
from transformers import AutoModelForCausalLM, AutoTokenizer, get_cosine_schedule_with_warmup

EVALS_DIR = Path(__file__).resolve().parent
REPO_ROOT = EVALS_DIR.parent


def encode_pair(tokenizer, prompt_msgs: list[dict], response: str) -> tuple[list[int], int]:
    prompt_str = tokenizer.apply_chat_template(
        prompt_msgs,
        tokenize=False,
        add_generation_prompt=True,
        enable_thinking=False,
    )
    full_str = tokenizer.apply_chat_template(
        prompt_msgs + [{"role": "assistant", "content": response}],
        tokenize=False,
        add_generation_prompt=False,
        enable_thinking=False,
    )
    prompt_ids = tokenizer.encode(prompt_str, add_special_tokens=False)
    full_ids = tokenizer.encode(full_str, add_special_tokens=False)
    assert full_ids[: len(prompt_ids)] == prompt_ids, "Prompt prefix mismatch in DPO chat template"
    return full_ids, len(prompt_ids)


def sequence_logprob(model, input_ids: torch.Tensor, prompt_len: int) -> torch.Tensor:
    logits = model(input_ids=input_ids).logits
    # Shift so logits[:, t] predicts input_ids[:, t + 1]
    shift_logits = logits[:, :-1, :]
    shift_labels = input_ids[:, 1:]
    log_probs = F.log_softmax(shift_logits.float(), dim=-1)
    token_lp = log_probs.gather(-1, shift_labels.unsqueeze(-1)).squeeze(-1)
    # Only sum log-probs over assistant response tokens (positions >= prompt_len - 1 in shifted)
    resp_lp = token_lp[:, prompt_len - 1 :]
    return resp_lp.sum(dim=-1)


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--model", default="Qwen/Qwen3-1.7B")
    p.add_argument("--sft-adapter", type=Path, required=True)
    p.add_argument("--data", type=Path, default=EVALS_DIR / "dpo_train.jsonl")
    p.add_argument("--out-dir", type=Path, default=REPO_ROOT / ".verification" / "qwen3-1.7b-sos-multitask-dpo")
    p.add_argument("--save-merged-dir", type=Path, default=None)
    p.add_argument("--epochs", type=int, default=2)
    p.add_argument("--grad-accum", type=int, default=4)
    p.add_argument("--lr", type=float, default=5e-5)
    p.add_argument("--beta", type=float, default=0.1)
    p.add_argument("--seed", type=int, default=42)
    args = p.parse_args()

    random.seed(args.seed)
    torch.manual_seed(args.seed)
    torch.cuda.manual_seed_all(args.seed)

    t0 = time.time()
    print(f"Loading {args.model} + SFT adapter {args.sft_adapter}...", flush=True)
    tokenizer = AutoTokenizer.from_pretrained(args.model)
    if tokenizer.pad_token_id is None:
        tokenizer.pad_token_id = tokenizer.eos_token_id

    raw_rows = [json.loads(line) for line in args.data.read_text(encoding="utf-8").splitlines() if line.strip()]
    pairs = []
    for r in raw_rows:
        c_ids, c_plen = encode_pair(tokenizer, r["prompt"], r["chosen"])
        r_ids, r_plen = encode_pair(tokenizer, r["prompt"], r["rejected"])
        pairs.append((c_ids, c_plen, r_ids, r_plen))
    print(f"Prepared {len(pairs)} DPO preference pairs", flush=True)

    base = AutoModelForCausalLM.from_pretrained(
        args.model,
        dtype=torch.float16,
        device_map="auto",
    )
    base.config.use_cache = False
    base.gradient_checkpointing_enable()

    # Load SFT adapter as trainable policy
    model = PeftModel.from_pretrained(base, str(args.sft_adapter), is_trainable=True)
    model.print_trainable_parameters()

    # Precompute reference log-probs from the SFT checkpoint (before DPO updates)
    print("Precomputing SFT reference log-probs...", flush=True)
    model.eval()
    ref_lps = []
    with torch.no_grad(), torch.amp.autocast("cuda", dtype=torch.float16):
        for c_ids, c_plen, r_ids, r_plen in pairs:
            c_t = torch.tensor([c_ids], dtype=torch.long, device=model.device)
            r_t = torch.tensor([r_ids], dtype=torch.long, device=model.device)
            ref_c = sequence_logprob(model, c_t, c_plen).item()
            ref_r = sequence_logprob(model, r_t, r_plen).item()
            ref_lps.append((ref_c, ref_r))

    indexed = list(range(len(pairs)))
    total_steps = math.ceil(len(pairs) / args.grad_accum) * args.epochs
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
        random.shuffle(indexed)
        running_loss = 0.0
        running_margin = 0.0
        optimizer.zero_grad(set_to_none=True)

        for step_i, idx in enumerate(indexed, 1):
            window_start = ((step_i - 1) // args.grad_accum) * args.grad_accum
            window_size = min(args.grad_accum, len(indexed) - window_start)
            c_ids, c_plen, r_ids, r_plen = pairs[idx]
            ref_c, ref_r = ref_lps[idx]
            c_t = torch.tensor([c_ids], dtype=torch.long, device=model.device)
            r_t = torch.tensor([r_ids], dtype=torch.long, device=model.device)

            with torch.amp.autocast("cuda", dtype=torch.float16):
                pol_c = sequence_logprob(model, c_t, c_plen)
                pol_r = sequence_logprob(model, r_t, r_plen)
                margin = (pol_c - ref_c) - (pol_r - ref_r)
                loss = -F.logsigmoid(args.beta * margin).mean() / window_size

            scaler.scale(loss).backward()
            running_loss += loss.item() * window_size
            running_margin += margin.item()

            if step_i % args.grad_accum == 0 or step_i == len(indexed):
                scaler.unscale_(optimizer)
                torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
                scaler.step(optimizer)
                scaler.update()
                scheduler.step()
                optimizer.zero_grad(set_to_none=True)
                global_step += 1

        print(
            f"DPO Epoch {epoch}/{args.epochs} | step {global_step}/{total_steps} "
            f"| loss={running_loss/len(indexed):.4f} | reward_margin={running_margin/len(indexed):.3f} "
            f"| {time.time() - train_start:.1f}s",
            flush=True,
        )

    args.out_dir.mkdir(parents=True, exist_ok=True)
    model.save_pretrained(args.out_dir)
    tokenizer.save_pretrained(args.out_dir)
    print(f"Saved DPO LoRA adapter to {args.out_dir} ({time.time() - t0:.1f}s)", flush=True)

    if args.save_merged_dir is not None:
        print(f"Merging LoRA weights into {args.save_merged_dir}...", flush=True)
        merged = model.merge_and_unload()
        args.save_merged_dir.mkdir(parents=True, exist_ok=True)
        merged.save_pretrained(args.save_merged_dir, safe_serialization=True)
        tokenizer.save_pretrained(args.save_merged_dir)
        print(f"Saved merged FP16 checkpoint to {args.save_merged_dir}", flush=True)


if __name__ == "__main__":
    main()
