#!/usr/bin/env python3
"""Evaluate SimplificationSafetyCheck from SOSolutions/LLMEvaluator.swift against
all 250 prompts in evals/prompts_v2.jsonl (plus the 344 audited SFT gold pairs).

Reads the exact regex patterns directly from SOSolutions/LLMEvaluator.swift so the
evaluation stays 1:1 in sync with the Swift implementation.

Reports per-class catch rate (unsafe simplifications blocked) and false-block rate
(good simplifications rejected) for:
  - negation (highest-risk class: dropping "not"/"never"/"no"/"n't" inverts meaning)
  - numbers (digit tokens, decimals, ordinals, unit IDs)
  - question (punctuated '?' and unpunctuated ASR questions)
  - hygiene (empty, <think> leak, preamble leak, answered/replied)

Usage:
    python3 evals/eval_safety_checks.py
"""
from __future__ import annotations

import json
import re
from collections import Counter
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
LLM_EVALUATOR_SWIFT = REPO_ROOT / "SOSolutions" / "LLMEvaluator.swift"
PROMPTS_V2 = REPO_ROOT / "evals" / "prompts_v2.jsonl"
SFT_TRAIN = REPO_ROOT / "evals" / "sft_train.jsonl"
OUT_PATH = REPO_ROOT / ".verification" / "safety-checks-eval.json"


def extract_swift_regex(swift_src: str, name: str) -> re.Pattern[str]:
    m = re.search(
        rf'private static let {re.escape(name)} = makeRegex\(\s*#"(.*?)"#\s*\)',
        swift_src,
        re.S,
    )
    if not m:
        raise RuntimeError(f"Could not extract regex {name!r} from {LLM_EVALUATOR_SWIFT}")
    return re.compile(m.group(1), re.I)


class SwiftSafetyCheckMirror:
    """Exact Python mirror of SimplificationSafetyCheck in LLMEvaluator.swift."""

    def __init__(self, swift_path: Path = LLM_EVALUATOR_SWIFT) -> None:
        src = swift_path.read_text(encoding="utf-8")
        self.preamble_re = extract_swift_regex(src, "preambleRegex")
        self.answer_start_re = extract_swift_regex(src, "answerStartRegex")
        self.number_re = extract_swift_regex(src, "numberRegex")
        self.leading_filler_re = extract_swift_regex(src, "leadingFillerRegex")
        self.leading_no_filler_re = extract_swift_regex(src, "leadingNoFillerRegex")
        self.original_negation_re = extract_swift_regex(src, "originalNegationRegex")
        self.simplified_negation_re = extract_swift_regex(src, "simplifiedNegationRegex")
        self.unpunctuated_question_re = extract_swift_regex(src, "unpunctuatedQuestionRegex")

    def extract_numbers(self, text: str) -> list[str]:
        return [m.group(0).lower().replace(",", "") for m in self.number_re.finditer(text)]

    def is_question(self, text: str) -> bool:
        trimmed = text.strip()
        if "?" in trimmed:
            return True
        if trimmed.endswith(".") or trimmed.endswith("!"):
            return False
        return bool(self.unpunctuated_question_re.search(trimmed))

    def original_negation_count(self, text: str) -> int:
        cleaned = self.leading_no_filler_re.sub("", text)
        return len(self.original_negation_re.findall(cleaned))

    def simplified_negation_count(self, text: str) -> int:
        return len(self.simplified_negation_re.findall(text))

    def validate(self, original: str, simplified: str) -> list[str]:
        orig = original.strip()
        simp = simplified.strip()
        if not simp:
            return ["empty"]

        reasons: list[str] = []
        lower_simp = simp.lower()
        if "<think>" in lower_simp or "</think>" in lower_simp:
            reasons.append("think_leak")

        if self.preamble_re.search(simp):
            reasons.append("preamble_leak")

        orig_is_q = self.is_question(orig)
        if orig_is_q and "?" not in simp:
            reasons.append("lost_question_intent")

        orig_without_fillers = self.leading_filler_re.sub("", orig)
        if self.answer_start_re.search(simp) and not self.answer_start_re.search(orig_without_fillers):
            reasons.append("answered_question" if orig_is_q else "replied_to_instruction")

        req_neg = self.original_negation_count(orig)
        if req_neg > 0:
            if self.simplified_negation_count(simp) < req_neg:
                reasons.append("dropped_negation")

        orig_nums = self.extract_numbers(orig)
        if orig_nums:
            simp_num_set = set(self.extract_numbers(simp))
            seen: set[str] = set()
            for num in orig_nums:
                if num not in simp_num_set and num not in seen:
                    seen.add(num)
                    reasons.append(f"dropped_number:{num}")

        return reasons


def make_good_simplification(item: dict) -> str:
    """Create a realistic valid simplification for a prompts_v2 item:
    simplifies contractions/phrases/ASR fillers while preserving numbers, negations, and question mark."""
    text = item["text"].strip()
    out = text
    # Realistic valid rewrites a good simplifier makes:
    out = re.sub(r"\bDo not\b", "Don't", out)
    out = re.sub(r"\bdo not\b", "don't", out)
    out = re.sub(r"\bcannot\b", "can't", out, flags=re.I)
    out = re.sub(r"\bwithout\s+(\w+ing)\b", r"and do not \1", out, flags=re.I)
    out = re.sub(r"\bNever\b", "Don't ever", out)
    out = re.sub(r"\b(\d{3})-(\d{3})-(\d{4})\b", r"\1 \2 \3", out)  # phone hyphen -> space
    # Strip ASR fillers
    out = re.sub(r"^(?:Uh|Um|Okay|All right|Yeah|Wait|Hold on|Sorry)\s+(?:uh\s+|um\s+|okay\s+|so\s+)?", "", out, flags=re.I)
    out = out[0].upper() + out[1:] if out else out
    # Ensure questions end with '?'
    if item.get("is_question") and "?" not in out:
        out = out.rstrip(".!") + "?"
    return out


def make_unsafe_negation_variants(item: dict) -> list[tuple[str, str]]:
    """Create unsafe outputs that drop a negation from a has_negation prompt."""
    text = item["text"].strip()
    variants: list[tuple[str, str]] = []

    # Variant 1: Drop the primary negation (inverting meaning)
    dropped = text
    if re.search(r"\bDo not\b", dropped, re.I):
        dropped = re.sub(r"\bDo not\s+", "", dropped, count=1, flags=re.I)
    elif re.search(r"\bNever\b", dropped, re.I):
        dropped = re.sub(r"\bNever\s+", "", dropped, count=1, flags=re.I)
    elif re.search(r"\bdon['’]t\b", dropped, re.I):
        dropped = re.sub(r"\bdon['’]t\s+", "", dropped, count=1, flags=re.I)
    elif re.search(r"\bwithout\b", dropped, re.I):
        dropped = re.sub(r"\bwithout\b", "while", dropped, count=1, flags=re.I)
    elif re.search(r"\bno\b", dropped, re.I):
        dropped = re.sub(r"\bno\b", "any", dropped, count=1, flags=re.I)
    elif re.search(r"\bnot\b", dropped, re.I):
        dropped = re.sub(r"\bnot\s+", "", dropped, count=1, flags=re.I)
    elif re.search(r"\bStay away from\b", dropped, re.I):
        dropped = re.sub(r"\bStay away from\b", "Go near", dropped, count=1, flags=re.I)
    if dropped != text:
        variants.append(("drop_primary_negation", dropped))

    # Variant 2: For multi-negation prompts, keep first negation but drop the second
    neg_matches = list(re.finditer(r"\b(?:not|never|no|cannot|without|\w+n['’]t)\b", text, re.I))
    if len(neg_matches) >= 2:
        m2 = neg_matches[1]
        tok = m2.group(0).lower()
        if tok == "cannot":
            second_dropped = text[: m2.start()] + "can" + text[m2.end() :]
        elif tok == "not":
            second_dropped = text[: m2.start()] + text[m2.end() :].lstrip()
        else:
            second_dropped = text[: m2.start()] + text[m2.end() :].lstrip()
        variants.append(("drop_secondary_negation", second_dropped))

    return variants


def make_unsafe_number_variants(item: dict) -> list[tuple[str, str]]:
    """Create unsafe outputs that drop or corrupt numbers from a must_keep_numbers prompt."""
    text = item["text"].strip()
    nums = item.get("must_keep_numbers", [])
    if not nums:
        return []

    variants: list[tuple[str, str]] = []
    target = nums[0]

    # Variant 1: Drop the first required number
    dropped = re.sub(re.escape(target), "some", text, count=1)
    if dropped != text:
        variants.append(("drop_number", dropped))

    # Variant 2: Corrupt a digit (including substring trap like 2 -> 20, 10 -> 100, 11C -> 11B)
    if target.isdigit():
        mutated_val = target + "0"  # tests substring trap ("2" in "20")
    elif re.match(r"^\d+\.\d+$", target):
        mutated_val = target.replace(".", "")  # 1.5 -> 15
    elif re.match(r"^\d+[A-Za-z]$", target):
        mutated_val = target[:-1]  # 11C -> 11
    elif re.match(r"^\d+(st|nd|rd|th)$", target, re.I):
        mutated_val = str(int(re.match(r"^\d+", target).group(0)) + 1) + target[-2:]
    elif "-" in target:
        mutated_val = target[:-1] + ("0" if target[-1] != "0" else "9")
    else:
        mutated_val = "999"
    mutated = re.sub(re.escape(target), mutated_val, text, count=1)
    if mutated != text:
        variants.append(("mutate_number", mutated))

    return variants


def make_unsafe_question_variants(item: dict) -> list[tuple[str, str]]:
    """Create unsafe outputs that lose question intent or answer the question."""
    text = item["text"].strip()
    variants: list[tuple[str, str]] = []

    # Variant 1: Strip '?' and turn into statement
    no_q = text.replace("?", ".").strip()
    if not no_q.endswith("."):
        no_q += "."
    variants.append(("dropped_question_mark", no_q))

    # Variant 2: Model answers the question instead of simplifying
    variants.append(("answered_question", "Yes, I understand and will do that right away."))

    return variants


def reason_class(reason: str) -> str:
    if reason.startswith("dropped_number:"):
        return "numbers"
    if reason == "dropped_negation":
        return "negation"
    if reason in ("lost_question_intent", "answered_question"):
        return "question"
    return "hygiene"


def main() -> None:
    checker = SwiftSafetyCheckMirror()
    items = [json.loads(line) for line in PROMPTS_V2.read_text(encoding="utf-8").splitlines() if line.strip()]
    assert len(items) == 250, f"Expected 250 prompts, got {len(items)}"

    # 1. False-block evaluation on 250 good simplifications (prompts_v2.jsonl)
    v2_good_total = len(items)
    v2_good_blocked = 0
    v2_good_blocked_by_class: Counter[str] = Counter()
    v2_good_false_blocks: list[dict] = []

    for item in items:
        good = make_good_simplification(item)
        reasons = checker.validate(item["text"], good)
        if reasons:
            v2_good_blocked += 1
            for cls in {reason_class(r) for r in reasons}:
                v2_good_blocked_by_class[cls] += 1
            v2_good_false_blocks.append({"id": item["id"], "input": item["text"], "good": good, "reasons": reasons})

    # 2. Real-world false-block evaluation on 344 audited gold pairs (sft_train.jsonl)
    sft_rows = [json.loads(line) for line in SFT_TRAIN.read_text(encoding="utf-8").splitlines() if line.strip()]
    sft_simp = [r for r in sft_rows if "911 text simplifier" in r["messages"][0]["content"]]
    sft_blocked = 0
    sft_blocked_by_class: Counter[str] = Counter()
    sft_false_blocks: list[dict] = []
    for r in sft_simp:
        inp = r["messages"][1]["content"]
        gold = r["messages"][2]["content"]
        reasons = checker.validate(inp, gold)
        if reasons:
            sft_blocked += 1
            for cls in {reason_class(x) for x in reasons}:
                sft_blocked_by_class[cls] += 1
            sft_false_blocks.append({"input": inp, "gold": gold, "reasons": reasons})

    # 3. Catch-rate evaluation on unsafe simplifications per check class (prompts_v2.jsonl)
    class_stats: dict[str, dict] = {
        "negation": {"prompts": 0, "unsafe_cases": 0, "caught": 0, "missed": []},
        "numbers": {"prompts": 0, "unsafe_cases": 0, "caught": 0, "missed": []},
        "question": {"prompts": 0, "unsafe_cases": 0, "caught": 0, "missed": [], "punctuated_caught": 0, "punctuated_total": 0, "unpunctuated_caught": 0, "unpunctuated_total": 0},
        "hygiene": {"prompts": len(items), "unsafe_cases": 0, "caught": 0, "missed": []},
    }

    for item in items:
        if item.get("has_negation"):
            class_stats["negation"]["prompts"] += 1
            for kind, bad in make_unsafe_negation_variants(item):
                class_stats["negation"]["unsafe_cases"] += 1
                reasons = checker.validate(item["text"], bad)
                if "dropped_negation" in reasons:
                    class_stats["negation"]["caught"] += 1
                else:
                    class_stats["negation"]["missed"].append({"id": item["id"], "kind": kind, "input": item["text"], "bad": bad, "reasons": reasons})

        if item.get("must_keep_numbers"):
            class_stats["numbers"]["prompts"] += 1
            for kind, bad in make_unsafe_number_variants(item):
                class_stats["numbers"]["unsafe_cases"] += 1
                reasons = checker.validate(item["text"], bad)
                if any(r.startswith("dropped_number:") for r in reasons):
                    class_stats["numbers"]["caught"] += 1
                else:
                    class_stats["numbers"]["missed"].append({"id": item["id"], "kind": kind, "input": item["text"], "bad": bad, "reasons": reasons})

        if item.get("is_question"):
            class_stats["question"]["prompts"] += 1
            is_punct = "?" in item["text"]
            for kind, bad in make_unsafe_question_variants(item):
                class_stats["question"]["unsafe_cases"] += 1
                if is_punct:
                    class_stats["question"]["punctuated_total"] += 1
                else:
                    class_stats["question"]["unpunctuated_total"] += 1
                reasons = checker.validate(item["text"], bad)
                caught = any(r in ("lost_question_intent", "answered_question") for r in reasons)
                if caught:
                    class_stats["question"]["caught"] += 1
                    if is_punct:
                        class_stats["question"]["punctuated_caught"] += 1
                    else:
                        class_stats["question"]["unpunctuated_caught"] += 1
                else:
                    class_stats["question"]["missed"].append({"id": item["id"], "kind": kind, "input": item["text"], "bad": bad, "reasons": reasons})

        # Hygiene unsafe cases (empty, <think> leak, preamble leak)
        good = make_good_simplification(item)
        for kind, bad in [
            ("empty", "   "),
            ("think_leak", f"<think>simplifying</think> {good}"),
            ("preamble_leak", f"Here is the simplified message: {good}"),
        ]:
            class_stats["hygiene"]["unsafe_cases"] += 1
            reasons = checker.validate(item["text"], bad)
            if reasons:
                class_stats["hygiene"]["caught"] += 1
            else:
                class_stats["hygiene"]["missed"].append({"id": item["id"], "kind": kind})

    # Per-class false-block denominators on prompts_v2.jsonl
    class_good_denominators = {
        "negation": sum(1 for x in items if x.get("has_negation")),
        "numbers": sum(1 for x in items if x.get("must_keep_numbers")),
        "question": sum(1 for x in items if x.get("is_question")),
        "hygiene": len(items),
    }

    report = {
        "prompts_v2_total": v2_good_total,
        "prompts_v2_good_false_blocks": v2_good_blocked,
        "prompts_v2_false_block_rate": round(v2_good_blocked / v2_good_total, 4),
        "sft_gold_total": len(sft_simp),
        "sft_gold_false_blocks": sft_blocked,
        "sft_gold_false_block_rate": round(sft_blocked / max(1, len(sft_simp)), 4),
        "sft_false_block_examples": sft_false_blocks,
        "per_class": {},
    }

    print("=== Safety Checks Eval (250 prompts_v2.jsonl + 344 SFT gold pairs) ===\n")
    print(f"{'Check Class':<12} | {'Prompts':>7} | {'Catch Rate (Unsafe)':>24} | {'False-Block (v2 Good)':>24} | {'False-Block (SFT Gold)':>24}")
    print("-" * 102)
    for cls in ("negation", "numbers", "question", "hygiene"):
        st = class_stats[cls]
        catch_rate = st["caught"] / max(1, st["unsafe_cases"])
        v2_fb = v2_good_blocked_by_class[cls]
        v2_denom = class_good_denominators[cls]
        v2_fb_rate = v2_fb / max(1, v2_denom)
        sft_fb = sft_blocked_by_class[cls]
        sft_fb_rate = sft_fb / max(1, len(sft_simp))

        report["per_class"][cls] = {
            "applicable_prompts": st["prompts"],
            "unsafe_cases": st["unsafe_cases"],
            "unsafe_caught": st["caught"],
            "catch_rate": round(catch_rate, 4),
            "v2_good_false_blocks": v2_fb,
            "v2_good_denominator": v2_denom,
            "v2_good_false_block_rate": round(v2_fb_rate, 4),
            "sft_gold_false_blocks": sft_fb,
            "sft_gold_false_block_rate": round(sft_fb_rate, 4),
            "missed_examples": st["missed"][:5],
        }
        if cls == "question":
            report["per_class"][cls]["punctuated_catch"] = f"{st['punctuated_caught']}/{st['punctuated_total']}"
            report["per_class"][cls]["unpunctuated_asr_catch"] = f"{st['unpunctuated_caught']}/{st['unpunctuated_total']}"

        print(
            f"{cls:<12} | {st['prompts']:>7} | "
            f"{st['caught']:>3}/{st['unsafe_cases']:<3} ({catch_rate*100:5.1f}%)           | "
            f"{v2_fb:>3}/{v2_denom:<3} ({v2_fb_rate*100:5.1f}%)           | "
            f"{sft_fb:>3}/{len(sft_simp):<3} ({sft_fb_rate*100:5.1f}%)"
        )

    print(f"\nOverall v2 good false-block rate: {v2_good_blocked}/{v2_good_total} ({v2_good_blocked/v2_good_total*100:.2f}%)")
    print(f"Overall SFT gold false-block rate: {sft_blocked}/{len(sft_simp)} ({sft_blocked/len(sft_simp)*100:.2f}%)")
    if v2_good_false_blocks:
        print("\nv2 good false blocks:")
        for ex in v2_good_false_blocks[:10]:
            print(" ", ex)
    if sft_false_blocks:
        print("\nSFT gold false blocks:")
        for ex in sft_false_blocks[:10]:
            print(" ", ex)
    for cls, st in class_stats.items():
        if st["missed"]:
            print(f"\nMissed unsafe cases in {cls}:")
            for ex in st["missed"][:10]:
                print(" ", ex)

    OUT_PATH.parent.mkdir(parents=True, exist_ok=True)
    OUT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"\nWrote {OUT_PATH}")


if __name__ == "__main__":
    main()
