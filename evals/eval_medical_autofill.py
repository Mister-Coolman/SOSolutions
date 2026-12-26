#!/usr/bin/env python3
"""Prototype & benchmark local Qwen 3 1.7B as a Medical History autofill classifier.

Tests the recommended Hybrid Classifier + Deterministic Formatter architecture:
  1. Qwen 3 1.7B (enable_thinking=False, temperature=0.0, max_new_tokens=32) classifies
     which MedicalProfile fields a dispatcher message is asking for and whether the
     question is about the caller (vs. a bystander/patient).
  2. Deterministic formatter builds exact, hallucination-free suggestion chips from
     non-empty MedicalProfile fields.

Usage:
    /home/ubuntu/.eval-venv/bin/python evals/eval_medical_autofill.py
"""
from __future__ import annotations

import argparse
import json
import re
import time
from pathlib import Path

import torch
from transformers import AutoModelForCausalLM, AutoTokenizer, BitsAndBytesConfig

VALID_FIELDS = {"name", "dob", "phone", "address", "medications", "allergies", "illnesses"}

SYSTEM_PROMPT = """You classify 911 dispatcher messages to check if the caller's saved Medical Profile can answer them.
Available profile fields: name, dob, phone, address, medications, allergies, illnesses.

Return ONLY valid JSON with two keys:
- "fields": list of requested field names from the list above (empty list [] if none match)
- "about_caller": true if asking about the caller or unspecified ("you"/"your"), false if clearly asking about another person ("he"/"she"/"the child"/"the patient"/"they")

Examples:
Input: "What is your full name and date of birth?"
Output: {"fields": ["name", "dob"], "about_caller": true}

Input: "Does he have any allergies or take daily medications?"
Output: {"fields": ["allergies", "medications"], "about_caller": false}

Input: "Press firmly on the wound until paramedics arrive."
Output: {"fields": [], "about_caller": true}"""

# (dispatcher_message, expected_fields, expected_about_caller)
TEST_CASES: list[tuple[str, list[str], bool]] = [
    # --- Caller questions ---
    ("What is your full name?", ["name"], True),
    ("Can you tell me your date of birth?", ["dob"], True),
    ("What is a good callback phone number for you in case we get disconnected?", ["phone"], True),
    ("What is the exact street address of your emergency?", ["address"], True),
    ("Do you take any daily medications or prescriptions?", ["medications"], True),
    ("Do you have any allergies to medications, food, or latex?", ["allergies"], True),
    ("Do you have any medical conditions like asthma, diabetes, or heart problems?", ["illnesses"], True),
    ("What is your name and callback number?", ["name", "phone"], True),
    ("Do you have any allergies or take any daily meds?", ["allergies", "medications"], True),
    ("Can you give me your full name, date of birth, and home address?", ["name", "dob", "address"], True),
    ("Are you diabetic, asthmatic, or do you have any chronic illnesses?", ["illnesses"], True),
    ("Nine one one what is the address of your emergency", ["address"], True),
    ("Uh can you tell me what prescriptions you're currently taking", ["medications"], True),
    ("What's your birthday?", ["dob"], True),
    ("Are you allergic to penicillin or any other drugs?", ["allergies"], True),
    ("Who am I speaking with today?", ["name"], True),
    ("If we lose connection, what phone number should I call back?", ["phone"], True),
    ("Do you have a history of seizures, high blood pressure, or heart disease?", ["illnesses"], True),
    ("Where are you located right now?", ["address"], True),
    ("Do you take blood thinners or heart medication?", ["medications"], True),

    # --- Bystander / third-party questions (about_caller MUST be False!) ---
    ("Does he have any allergies?", ["allergies"], False),
    ("What medications does she take every day?", ["medications"], False),
    ("Does the patient have a history of diabetes or heart problems?", ["illnesses"], False),
    ("What is her full name and date of birth?", ["name", "dob"], False),
    ("Does the child have any known drug allergies?", ["allergies"], False),
    ("Is he taking any blood thinners or prescription drugs?", ["medications"], False),
    ("What is the patient's medical history?", ["illnesses"], False),
    ("Does she have any allergies or daily medications we should tell paramedics?", ["allergies", "medications"], False),
    ("What is his date of birth?", ["dob"], False),
    ("Does the injured man have any chronic health conditions?", ["illnesses"], False),

    # --- Non-profile questions & instructions (fields MUST be []) ---
    ("Is the person awake and breathing normally?", [], False),
    ("Are you safe right now?", [], True),
    ("Put your phone on silent and stay hidden.", [], True),
    ("Keep pressing firmly on the bleeding wound until paramedics arrive.", [], True),
    ("Can you see any smoke or flames where you are?", [], True),
    ("How many people are injured?", [], True),
    ("Do not hang up the phone.", [], True),
    ("What color was the suspect's car?", [], True),
    ("Paramedics are about 3 minutes away.", [], True),
    ("Can you unlock the front door and turn on the porch light?", [], True),
    ("Is the bleeding slowing down?", [], True),
    ("Give 30 chest compressions followed by 2 rescue breaths.", [], True),
    ("Do not move him unless he is in immediate danger.", [], False),
    ("Is there a gate code for the paramedics?", [], True),
    ("How long has the seizure lasted so far?", [], True),
    ("Can you hear the sirens outside?", [], True),
    ("Are there any aggressive pets in the house?", [], True),
    ("Did she hit her head when she fell?", [], False),
    ("Stay on the line with me until officers knock.", [], True),
    ("What happened?", [], True),
]


def parse_json_output(raw: str) -> tuple[set[str], bool | None, bool]:
    m = re.search(r"\{.*\}", raw, re.S)
    if not m:
        return set(), None, False
    try:
        obj = json.loads(m.group(0))
        fields = {f for f in obj.get("fields", []) if f in VALID_FIELDS}
        about_caller = obj.get("about_caller")
        return fields, about_caller if isinstance(about_caller, bool) else None, True
    except Exception:
        return set(), None, False


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--model", default="Qwen/Qwen3-1.7B")
    p.add_argument("--lora-adapter", type=Path, default=None)
    p.add_argument("--load-in-4bit", action="store_true")
    p.add_argument("--out-dir", type=Path, default=Path(".verification/eval-medical-autofill"))
    args = p.parse_args()

    device = "cuda" if torch.cuda.is_available() else "cpu"
    tokenizer = AutoTokenizer.from_pretrained(args.model)
    load_kwargs: dict = {"device_map": "auto" if device == "cuda" else None}
    if args.load_in_4bit and device == "cuda":
        load_kwargs["quantization_config"] = BitsAndBytesConfig(
            load_in_4bit=True,
            bnb_4bit_quant_type="nf4",
            bnb_4bit_compute_dtype=torch.float16,
            bnb_4bit_use_double_quant=True,
        )
    else:
        load_kwargs["dtype"] = torch.float16 if device == "cuda" else torch.float32
    model = AutoModelForCausalLM.from_pretrained(args.model, **load_kwargs)
    if args.lora_adapter is not None:
        from peft import PeftModel
        model = PeftModel.from_pretrained(model, str(args.lora_adapter))
        if not args.load_in_4bit:
            model = model.merge_and_unload()
    model.eval()

    exact_fields = 0
    caller_correct = 0
    caller_applicable = 0
    valid_json = 0
    false_positives = 0
    non_profile_total = 0
    bystander_leaks = 0
    bystander_total = 0
    latencies = []
    results = []

    for msg, exp_fields, exp_about_caller in TEST_CASES:
        prompt_str = tokenizer.apply_chat_template(
            [
                {"role": "system", "content": SYSTEM_PROMPT},
                {"role": "user", "content": msg},
            ],
            tokenize=False,
            add_generation_prompt=True,
            enable_thinking=False,
        )
        enc = tokenizer(prompt_str, return_tensors="pt").to(model.device)
        t0 = time.time()
        with torch.no_grad():
            out_ids = model.generate(
                **enc,
                max_new_tokens=40,
                do_sample=False,
                pad_token_id=tokenizer.eos_token_id,
            )
        lat_ms = (time.time() - t0) * 1000
        latencies.append(lat_ms)
        raw = tokenizer.decode(out_ids[0][enc["input_ids"].shape[1] :], skip_special_tokens=True).strip()
        pred_fields, pred_about_caller, ok_json = parse_json_output(raw)
        if ok_json:
            valid_json += 1
        exp_set = set(exp_fields)
        fields_ok = pred_fields == exp_set
        if fields_ok:
            exact_fields += 1

        if not exp_set:
            non_profile_total += 1
            if pred_fields:
                false_positives += 1
        else:
            caller_applicable += 1
            if pred_about_caller == exp_about_caller:
                caller_correct += 1
            if not exp_about_caller:
                bystander_total += 1
                if pred_about_caller is True:
                    bystander_leaks += 1

        results.append({
            "input": msg,
            "expected_fields": exp_fields,
            "expected_about_caller": exp_about_caller,
            "pred_fields": sorted(pred_fields),
            "pred_about_caller": pred_about_caller,
            "raw": raw,
            "fields_ok": fields_ok,
            "latency_ms": round(lat_ms, 1),
        })

    summary = {
        "model": args.model,
        "total_cases": len(TEST_CASES),
        "valid_json_rate": round(valid_json / len(TEST_CASES), 4),
        "exact_field_match": f"{exact_fields}/{len(TEST_CASES)} ({exact_fields/len(TEST_CASES):.1%})",
        "about_caller_accuracy_on_profile_qs": f"{caller_correct}/{caller_applicable} ({caller_correct/max(1,caller_applicable):.1%})",
        "non_profile_false_positives": f"{false_positives}/{non_profile_total}",
        "bystander_leaks": f"{bystander_leaks}/{bystander_total}",
        "avg_latency_ms_t4": round(sum(latencies) / len(latencies), 1),
    }
    args.out_dir.mkdir(parents=True, exist_ok=True)
    (args.out_dir / "results.jsonl").write_text(
        "\n".join(json.dumps(r) for r in results) + "\n", encoding="utf-8"
    )
    (args.out_dir / "summary.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(summary, indent=2))
    print("\n--- Mismatches ---")
    for r in results:
        bad_caller = bool(r["expected_fields"]) and (r["pred_about_caller"] != r["expected_about_caller"])
        if not r["fields_ok"] or bad_caller:
            print(f"  IN : {r['input']}\n  EXP: fields={r['expected_fields']} about_caller={r['expected_about_caller']}\n  GOT: {r['raw']}")


if __name__ == "__main__":
    main()
