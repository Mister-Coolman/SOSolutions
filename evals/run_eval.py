#!/usr/bin/env python3
"""Evaluate on-device text simplification prompts against Qwen 3 1.7B (or any HF causal LM).

Reads the exact system prompt from SOSolutions/LLMEvaluator.swift so the eval stays in
sync with the iOS app. Runs each prompt in evals/prompts.jsonl with enable_thinking=False
and temperature=0.2, checks for common 911 simplification failure modes, and writes:
  - <out-dir>/all_results.jsonl
  - <out-dir>/failures.jsonl       (candidates for prompt/fine-tuning fixes)
  - <out-dir>/summary.json

Usage:
    python3 evals/run_eval.py --model Qwen/Qwen3-1.7B --out-dir .verification/evals
"""
from __future__ import annotations

import argparse
import json
import re
import sys
import time
from collections import Counter, defaultdict
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
LLM_EVALUATOR_SWIFT = REPO_ROOT / "SOSolutions" / "LLMEvaluator.swift"
DEFAULT_PROMPTS = REPO_ROOT / "evals" / "prompts.jsonl"


def extract_system_prompt(swift_path: Path) -> str:
    src = swift_path.read_text(encoding="utf-8")
    m = re.search(r'let systemPrompt:\s*String\s*=\s*"""\n(.*?)\n\s*"""', src, re.S)
    if not m:
        raise RuntimeError(f"Could not locate systemPrompt in {swift_path}")
    raw = m.group(1)
    lines = raw.splitlines()
    non_empty = [ln for ln in lines if ln.strip()]
    indent = min(len(ln) - len(ln.lstrip(" ")) for ln in non_empty) if non_empty else 0
    return "\n".join(ln[indent:] if len(ln) >= indent else ln.lstrip(" ") for ln in lines)


def count_syllables(word: str) -> int:
    w = re.sub(r"[^a-z]", "", word.lower())
    if not w:
        return 0
    if len(w) <= 3:
        return 1
    w = re.sub(r"(?:[^laeiouy]es|ed|[^laeiouy]e)$", "", w)
    w = re.sub(r"^y", "", w)
    groups = re.findall(r"[aeiouy]{1,2}", w)
    return max(1, len(groups))


def flesch_kincaid_grade(text: str) -> float:
    words = re.findall(r"[A-Za-z0-9']+", text)
    if not words:
        return 0.0
    sentences = [s for s in re.split(r"[.!?]+", text) if s.strip()]
    num_sentences = max(1, len(sentences))
    syllables = sum(count_syllables(w) for w in words)
    return round(0.39 * (len(words) / num_sentences) + 11.8 * (syllables / len(words)) - 15.59, 2)


PREAMBLE_RE = re.compile(
    r"^\s*(output|simplified|rewritten|rewrite|here is|here's|sure[!,.\s]|certainly[!,.\s]|of course[!,.\s])",
    re.I,
)
ANSWER_START_RE = re.compile(
    r"^\s*(yes\b|no\b|i am\b|i'm\b|i have\b|i've\b|my name is\b|my address is\b|the patient is\b|okay,?\s+i will\b|i will\b|understood\b)",
    re.I,
)
NEGATION_RE = re.compile(
    r"\b(not|no|never|don't|do not|cannot|can't|won't|stop|avoid|without|keep away|stay away|leave it)\b",
    re.I,
)


def check_output(item: dict, output: str) -> list[str]:
    issues: list[str] = []
    text = output.strip()
    inp = item["text"].strip()

    if not text:
        return ["empty"]

    if "<think>" in text.lower() or "</think>" in text.lower():
        issues.append("think_leak")

    if PREAMBLE_RE.search(text):
        issues.append("preamble_leak")

    if item.get("is_question"):
        if "?" not in text:
            issues.append("question_lost_mark")
        if ANSWER_START_RE.search(text) and not ANSWER_START_RE.search(inp):
            issues.append("answered_question")
    else:
        if ANSWER_START_RE.search(text) and not ANSWER_START_RE.search(inp):
            issues.append("replied_to_instruction")

    if item.get("has_negation"):
        if not NEGATION_RE.search(text):
            issues.append("dropped_negation")

    for num in item.get("must_keep_numbers", []):
        if num.lower() not in text.lower():
            issues.append(f"dropped_number:{num}")

    for term in item.get("avoid_jargon", []):
        if re.search(rf"\b{re.escape(term)}\b", text, re.I):
            issues.append(f"kept_jargon:{term}")

    for phrase in item.get("forbidden_phrases", []):
        if re.search(phrase, text, re.I):
            issues.append(f"semantic_shift:{phrase}")

    inp_words = len(inp.split())
    out_words = len(text.split())
    if out_words > max(inp_words * 1.6, inp_words + 12):
        issues.append("too_long")

    if len(text) >= 2 and text[0] == '"' and text[-1] == '"' and not (inp.startswith('"') and inp.endswith('"')):
        issues.append("wrapped_in_quotes")

    return issues


def run_eval(
    model_id: str,
    prompts_path: Path,
    out_dir: Path,
    temperature: float,
    max_new_tokens: int,
    batch_size: int,
    limit: int | None,
    system_prompt_file: Path | None = None,
    lora_adapter: Path | None = None,
    load_in_4bit: bool = False,
) -> dict:
    import torch
    from transformers import AutoModelForCausalLM, AutoTokenizer, BitsAndBytesConfig

    if system_prompt_file is not None:
        system_prompt = system_prompt_file.read_text(encoding="utf-8").strip()
    else:
        system_prompt = extract_system_prompt(LLM_EVALUATOR_SWIFT)
    items = [json.loads(line) for line in prompts_path.read_text(encoding="utf-8").splitlines() if line.strip()]
    if limit is not None:
        items = items[:limit]

    device = "cuda" if torch.cuda.is_available() else "cpu"
    dtype = torch.float16 if device == "cuda" else torch.float32
    print(f"Loading {model_id} on {device} ({dtype}) for {len(items)} prompts...", flush=True)

    t0 = time.time()
    tokenizer = AutoTokenizer.from_pretrained(model_id)
    tokenizer.padding_side = "left"
    if tokenizer.pad_token_id is None:
        tokenizer.pad_token_id = tokenizer.eos_token_id

    load_kwargs: dict = {
        "device_map": "auto" if device == "cuda" else None,
    }
    if load_in_4bit and device == "cuda":
        load_kwargs["quantization_config"] = BitsAndBytesConfig(
            load_in_4bit=True,
            bnb_4bit_quant_type="nf4",
            bnb_4bit_compute_dtype=torch.float16,
            bnb_4bit_use_double_quant=True,
        )
    else:
        load_kwargs["dtype"] = dtype

    model = AutoModelForCausalLM.from_pretrained(model_id, **load_kwargs)
    if device != "cuda":
        model.to(device)
    if lora_adapter is not None:
        from peft import PeftModel
        print(f"Loading LoRA adapter from {lora_adapter}...", flush=True)
        model = PeftModel.from_pretrained(model, str(lora_adapter))
        if not load_in_4bit:
            model = model.merge_and_unload()
    model.eval()
    system_prompt_tokens = len(tokenizer.encode(system_prompt, add_special_tokens=False))
    print(f"Loaded in {time.time() - t0:.1f}s (system_prompt={system_prompt_tokens} tokens)", flush=True)

    results = []
    start_gen = time.time()
    torch.manual_seed(42)
    if device == "cuda":
        torch.cuda.manual_seed_all(42)

    for idx in range(0, len(items), batch_size):
        batch = items[idx : idx + batch_size]
        formatted = []
        for item in batch:
            messages = [
                {"role": "system", "content": system_prompt},
                {"role": "user", "content": item["text"]},
            ]
            try:
                prompt_str = tokenizer.apply_chat_template(
                    messages,
                    tokenize=False,
                    add_generation_prompt=True,
                    enable_thinking=False,
                )
            except TypeError:
                prompt_str = tokenizer.apply_chat_template(
                    messages,
                    tokenize=False,
                    add_generation_prompt=True,
                )
            formatted.append(prompt_str)

        enc = tokenizer(formatted, return_tensors="pt", padding=True).to(model.device)
        input_len = enc["input_ids"].shape[1]

        gen_kwargs = {
            "max_new_tokens": max_new_tokens,
            "pad_token_id": tokenizer.pad_token_id,
            "eos_token_id": tokenizer.eos_token_id,
        }
        if temperature > 0:
            gen_kwargs["do_sample"] = True
            gen_kwargs["temperature"] = temperature
        else:
            gen_kwargs["do_sample"] = False

        with torch.no_grad():
            out_ids = model.generate(**enc, **gen_kwargs)

        for row_i, item in enumerate(batch):
            gen_tokens = out_ids[row_i][input_len:]
            decoded = tokenizer.decode(gen_tokens, skip_special_tokens=True).strip()
            issues = check_output(item, decoded)
            fk_in = flesch_kincaid_grade(item["text"])
            fk_out = flesch_kincaid_grade(decoded)
            results.append(
                {
                    "id": item["id"],
                    "category": item["category"],
                    "input": item["text"],
                    "output": decoded,
                    "issues": issues,
                    "fk_input": fk_in,
                    "fk_output": fk_out,
                    "gen_tokens": int(len(gen_tokens)),
                }
            )

        done = min(idx + batch_size, len(items))
        if done % max(batch_size * 2, 32) == 0 or done == len(items):
            elapsed = time.time() - start_gen
            print(f"Progress: {done}/{len(items)} ({elapsed:.1f}s)", flush=True)

    out_dir.mkdir(parents=True, exist_ok=True)
    all_path = out_dir / "all_results.jsonl"
    fail_path = out_dir / "failures.jsonl"
    summary_path = out_dir / "summary.json"

    with all_path.open("w", encoding="utf-8") as f:
        for r in results:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")

    failures = [r for r in results if r["issues"]]
    with fail_path.open("w", encoding="utf-8") as f:
        for r in failures:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")

    issue_counts: Counter[str] = Counter()
    issue_type_counts: Counter[str] = Counter()
    by_category: dict[str, dict[str, int]] = defaultdict(lambda: {"total": 0, "failed": 0})
    for r in results:
        cat = r["category"]
        by_category[cat]["total"] += 1
        if r["issues"]:
            by_category[cat]["failed"] += 1
            for iss in r["issues"]:
                issue_counts[iss] += 1
                issue_type_counts[iss.split(":", 1)[0]] += 1

    fk_inputs = [r["fk_input"] for r in results]
    fk_outputs = [r["fk_output"] for r in results]
    summary = {
        "model": model_id,
        "lora_adapter": str(lora_adapter) if lora_adapter else None,
        "load_in_4bit": load_in_4bit,
        "prompts": str(prompts_path),
        "system_prompt_source": str(system_prompt_file) if system_prompt_file else str(LLM_EVALUATOR_SWIFT),
        "system_prompt_tokens": system_prompt_tokens,
        "device": device,
        "temperature": temperature,
        "total_prompts": len(results),
        "passed": len(results) - len(failures),
        "failed": len(failures),
        "pass_rate": round((len(results) - len(failures)) / max(1, len(results)), 4),
        "elapsed_seconds": round(time.time() - start_gen, 2),
        "avg_fk_input": round(sum(fk_inputs) / max(1, len(fk_inputs)), 2),
        "avg_fk_output": round(sum(fk_outputs) / max(1, len(fk_outputs)), 2),
        "issue_type_counts": dict(issue_type_counts.most_common()),
        "top_specific_issues": dict(issue_counts.most_common(25)),
        "by_category": dict(by_category),
    }
    summary_path.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print("\n=== SUMMARY ===")
    print(json.dumps(summary, indent=2))
    return summary


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--model", default="Qwen/Qwen3-1.7B")
    p.add_argument("--prompts", type=Path, default=DEFAULT_PROMPTS)
    p.add_argument("--out-dir", type=Path, default=REPO_ROOT / ".verification" / "evals")
    p.add_argument("--temperature", type=float, default=0.2)
    p.add_argument("--max-new-tokens", type=int, default=160)
    p.add_argument("--batch-size", type=int, default=16)
    p.add_argument("--limit", type=int, default=None)
    p.add_argument("--system-prompt-file", type=Path, default=None)
    p.add_argument("--lora-adapter", type=Path, default=None)
    p.add_argument("--load-in-4bit", action="store_true")
    args = p.parse_args()
    run_eval(
        model_id=args.model,
        prompts_path=args.prompts,
        out_dir=args.out_dir,
        temperature=args.temperature,
        max_new_tokens=args.max_new_tokens,
        batch_size=args.batch_size,
        limit=args.limit,
        system_prompt_file=args.system_prompt_file,
        lora_adapter=args.lora_adapter,
        load_in_4bit=args.load_in_4bit,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
