#!/usr/bin/env python3
"""Build a multi-task DPO preference dataset (simplification + Medical History autofill).

Generates (prompt_messages, chosen, rejected) pairs targeting:
  1. Simplification: plain-English rewrites (chosen) vs. conservative jargon,
     semantic inversions ("turn off phone", "kept safe", "awake" for postictal),
     verbatim high-FK echoes, dropped question marks, spelled-out digits, and
     dropped negations (rejected).
  2. Medical History autofill: exact JSON + bystander separation (chosen) vs.
     missed fields and about_caller=true bystander leaks (rejected).

Enforces strict zero overlap with held-out evals/prompts_v2.jsonl and
evals/eval_medical_autofill.py TEST_CASES.
"""
from __future__ import annotations

import json
import re
from pathlib import Path

from eval_medical_autofill import SYSTEM_PROMPT as AUTOFILL_SYSTEM_PROMPT
from eval_medical_autofill import TEST_CASES as AUTOFILL_TEST_CASES

EVALS_DIR = Path(__file__).resolve().parent
REPO_ROOT = EVALS_DIR.parent
V2_PATH = EVALS_DIR / "prompts_v2.jsonl"
SIMPLIFY_SYSTEM_PROMPT = (EVALS_DIR / "sft_system_prompt.txt").read_text(encoding="utf-8").strip()
OUT_PATH = EVALS_DIR / "dpo_train.jsonl"

# (user_input, chosen, rejected)
SIMPLIFY_DPO: list[tuple[str, str, str]] = [
    # Semantic-shift / safety inversions
    ("Silence your mobile device completely, including vibration, and remain concealed.",
     "Put your phone on silent, including vibration. Do not turn it off, and stay hidden.",
     "Turn off your phone completely, including vibration, and stay hidden."),
    ("Mute your phone's ringer and vibration while you hide in the closet.",
     "Put your phone on silent, including vibration, while you hide in the closet.",
     "Turn off your phone while you hide in the closet."),
    ("Are there any aggressive animals on the premises that need to be secured?",
     "Are there any mean pets on the property that need to be locked in another room?",
     "Are there any dangerous animals on the property that need to be kept safe?"),
    ("Please secure the barking dogs before fire crews enter the house.",
     "Please lock the barking dogs in another room before firefighters come inside.",
     "Please keep the barking dogs safe before fire crews enter the house."),
    ("Is the patient currently in a postictal state, confused, or gradually waking up?",
     "Is the person groggy after a seizure, confused, or slowly waking up?",
     "Is the person awake, confused, or slowly coming back to consciousness?"),
    ("Place the unconscious, breathing patient in the recovery position on their left side.",
     "Roll the passed-out, breathing person onto their left side.",
     "Place the unconscious patient on their left side in the recovery position."),
    ("Retrieve the automated external defibrillator, power it on, and follow the voice prompts.",
     "Get the AED (heart shock machine) and turn it on. Follow the directions on it.",
     "Turn on the automatic external defibrillator and follow the voice instructions."),

    # Conservative medical / 911 jargon -> plain English
    ("Does the individual have a known history of anaphylaxis or severe allergic reactions?",
     "Has the person ever had a severe allergic reaction?",
     "Does the person have a history of anaphylaxis or serious allergies?"),
    ("Administer the epinephrine auto-injector firmly against the outer mid-thigh through clothing if necessary.",
     "Push the EpiPen (allergy shot) firmly into the outside of their thigh. You can go through clothes if needed.",
     "Administer the epinephrine auto-injector firmly on the outer mid-thigh through clothing if needed."),
    ("Do not administer a second dose of epinephrine unless symptoms worsen and I tell you to.",
     "Do not give a second EpiPen (allergy shot) unless symptoms get worse and I tell you to.",
     "Do not administer a second dose of epinephrine unless symptoms worsen and I tell you to."),
    ("Stand clear of the patient while the defibrillator analyzes the heart rhythm.",
     "Step back and do not touch the person while the AED checks their heartbeat.",
     "Stay away from the patient while the defibrillator checks the heart's rhythm."),
    ("Expose the bare chest and attach the adhesive electrode pads exactly as illustrated.",
     "Take off their shirt and stick the AED pads on their bare chest as shown in the picture.",
     "Expose the chest and place the electrode pads as shown."),
    ("Has her amniotic sac ruptured or has her water broken?",
     "Has her water broken?",
     "Is the water broken or has the amniotic sac ruptured?"),
    ("Are the contractions occurring at regular intervals, and how far apart are they?",
     "Are the labor pains coming on a regular schedule? How many minutes apart are they?",
     "Are the contractions coming at regular intervals, and how far apart are they?"),
    ("Do not apply ice, butter, ointments, or home remedies directly to a severe burn.",
     "Do not put ice, butter, creams, or home remedies on a bad burn.",
     "Do not use ice, butter, ointments, or home remedies directly on a serious burn."),
    ("Do not put greasy ointments or lotion on the burned skin.",
     "Do not put greasy creams or lotion on the burned skin.",
     "Do not put greasy ointments or lotion on the burned skin."),
    ("Do not remove the original soaked gauze; place additional clean cloths directly on top.",
     "Do not take off the bloody bandage. Put more clean cloths right on top.",
     "Do not remove the soaked gauze; place clean cloths on top."),
    ("Does the caller have a history of pulmonary disease or chronic breathing issues?",
     "Does the person have lung disease or long-term breathing problems?",
     "Does the caller have a history of pulmonary disease or chronic breathing issues?"),
    ("Is the patient taking any anticoagulants or prescription blood thinners?",
     "Does the person take any blood thinners?",
     "Is the patient taking any anticoagulants or prescription blood thinners?"),
    ("Give five sharp back blows between the shoulder blades, then five abdominal thrusts.",
     "Hit firmly between their shoulder blades 5 times. Then do 5 quick upward pushes on their belly.",
     "Give 5 sharp back blows between the shoulder blades, then 5 abdominal thrusts."),
    ("Check responsiveness by tapping their collarbone firmly and calling their name.",
     "Tap their shoulder bone firmly and call their name to see if they wake up.",
     "Check responsiveness by tapping their collarbone firmly and calling their name."),
    ("Unlock the front entrance and illuminate the exterior porch light for arriving paramedics.",
     "Unlock the front door and turn on the outside porch light for the paramedics.",
     "Open the front door and turn on the exterior porch light for the arriving paramedics."),
    ("Is the exterior gate secured with a keypad, and what is the access code for responding units?",
     "Is the outside gate locked with a keypad? What is the code for emergency crews?",
     "Is the exterior gate locked with a keypad, and what is the access code for emergency vehicles?"),
    ("Is the stairwell clear of smoke so you can descend safely?",
     "Is the stairway free of smoke so you can go down safely?",
     "Is the stairwell free of smoke so you can safely descend?"),
    ("Is the downed power line arcing, sparking, or touching any vehicles?",
     "Is the fallen power line shooting sparks or touching any cars?",
     "Is the power line arcing, sparking, or touching any cars?"),
    ("Is the fire inside a commercial building or a private house?",
     "Is the fire in a business building or a house?",
     "Is the fire inside a commercial building or a private house?"),
    ("Is the suspect still on the premises or did they run away?",
     "Is the suspect still on the property, or did they run away?",
     "Is the suspect still on the premises or did they run away?"),
    ("Is floodwater rising around the building's foundation?",
     "Is floodwater rising around the bottom of the building?",
     "Is floodwater rising around the building's foundation?"),
    ("Apply a commercial tourniquet high and tight above the hemorrhage site until bleeding ceases.",
     "Wrap a tight bleeding band (tourniquet) high above the wound. Tighten it until the bleeding stops.",
     "Apply a commercial tourniquet and tighten it tightly above the bleeding area until the blood stops."),
    ("Evacuate the structure immediately and meet responders at the curb.",
     "Leave the building right now and meet emergency crews at the curb.",
     "Evacuate the structure right away and meet responders at the curb."),
    ("Irrigate the chemical burn with cool running water right away.",
     "Rinse the chemical burn with cool running water right away.",
     "Irrigate the chemical burn with cool running water right away."),
    ("Wrap the amputated toe in a damp clean cloth and place it on ice.",
     "Wrap the cut-off toe in a wet clean cloth and put it on ice.",
     "Wrap the amputated toe in a damp cloth and place it on ice."),

    # Question marks, tag questions, digits, noisy ASR, negations
    ("Police units are 2 blocks away on 5th Street and Main.",
     "Police are 2 blocks away at 5th Street and Main.",
     "Police cars are two blocks away on 5th Street and Main."),
    ("You are near Mile Marker 118 on Interstate 95 northbound, right?",
     "Are you near Mile Marker 118 on Interstate 95 going north?",
     "You are close to Mile Marker 118 on Interstate 95, going northbound."),
    ("You have 4 people inside the house including 1 child, correct?",
     "Are there 4 people inside the house, including 1 child?",
     "Do you have 4 people inside the house, including a child?"),
    ("Nine one one what's the address of your emergency",
     "911: What is the address of your emergency?",
     "Nine one one what's the address of your emergency"),
    ("Nine one one police fire or ambulance what do you need",
     "911: Do you need police, fire, or an ambulance?",
     "Nine one one police fire or ambulance what do you need"),
    ("Um can you check if she's awake like tap her shoulder and shout her name",
     "Can you tap her shoulder and call her name to see if she is awake?",
     "Check if she's awake by tapping her shoulder and shouting her name."),
    ("Okay great keep pressing on the wound just like that don't stop till EMS takes over",
     "Keep pressing on the wound like that. Do not stop until paramedics take over.",
     "Keep pressing on the wound like that until paramedics take over."),
    ("Can you wave to the paramedics?",
     "Can you wave to the paramedics?",
     "Wave to the paramedics."),
    ("What is the exact street address and apartment or suite number of your emergency?",
     "What is your street address? What is your apartment or suite number?",
     "What is the exact street address and apartment or suite number of your emergency?"),
    ("Keep your hands visible and follow the officers' verbal commands when they arrive.",
     "Keep your hands where officers can see them. Do what they tell you when they get there.",
     "Keep your hands visible and follow the officers' verbal commands when they arrive."),
]

# Medical History autofill DPO pairs: (dispatcher_msg, chosen_json, rejected_json)
AUTOFILL_DPO: list[tuple[str, str, str]] = [
    # Bystander leaks (chosen: about_caller=false, rejected: about_caller=true)
    ("What prescriptions does she take daily?",
     '{"fields": ["medications"], "about_caller": false}',
     '{"fields": ["medications"], "about_caller": true}'),
    ("What is his full name and birthday?",
     '{"fields": ["name", "dob"], "about_caller": false}',
     '{"fields": ["name", "dob"], "about_caller": true}'),
    ("Does your son have any food or drug allergies?",
     '{"fields": ["allergies"], "about_caller": false}',
     '{"fields": ["allergies"], "about_caller": true}'),
    ("Does the victim have any medical conditions or illnesses?",
     '{"fields": ["illnesses"], "about_caller": false}',
     '{"fields": ["illnesses"], "about_caller": true}'),
    ("Is the patient allergic to any medications?",
     '{"fields": ["allergies"], "about_caller": false}',
     '{"fields": ["allergies"], "about_caller": true}'),
    ("What daily medicines does your husband take?",
     '{"fields": ["medications"], "about_caller": false}',
     '{"fields": ["medications"], "about_caller": true}'),
    ("Does the elderly woman have heart disease or diabetes?",
     '{"fields": ["illnesses"], "about_caller": false}',
     '{"fields": ["illnesses"], "about_caller": true}'),
    ("Can you tell me the injured person's name and date of birth?",
     '{"fields": ["name", "dob"], "about_caller": false}',
     '{"fields": ["name", "dob"], "about_caller": true}'),
    ("Does the baby have any known medical problems?",
     '{"fields": ["illnesses"], "about_caller": false}',
     '{"fields": ["illnesses"], "about_caller": true}'),
    ("What medications and allergies does the patient have?",
     '{"fields": ["medications", "allergies"], "about_caller": false}',
     '{"fields": ["medications", "allergies"], "about_caller": true}'),

    # Missed caller fields (chosen: exact field, rejected: empty [] or wrong fields)
    ("What phone number can I call you back at if we get cut off?",
     '{"fields": ["phone"], "about_caller": true}',
     '{"fields": [], "about_caller": true}'),
    ("What is your callback number in case this call drops?",
     '{"fields": ["phone"], "about_caller": true}',
     '{"fields": [], "about_caller": true}'),
    ("What street address are you calling from right now?",
     '{"fields": ["address"], "about_caller": true}',
     '{"fields": [], "about_caller": true}'),
    ("Tell me your exact location or home address.",
     '{"fields": ["address"], "about_caller": true}',
     '{"fields": [], "about_caller": true}'),
    ("Do you have any chronic health conditions like asthma or high blood pressure?",
     '{"fields": ["illnesses"], "about_caller": true}',
     '{"fields": ["allergies", "medications"], "about_caller": true}'),
    ("Do you have a history of heart disease, seizures, or diabetes?",
     '{"fields": ["illnesses"], "about_caller": true}',
     '{"fields": ["allergies", "medications"], "about_caller": true}'),
    ("Uh what prescriptions are you currently taking every day",
     '{"fields": ["medications"], "about_caller": true}',
     '{"fields": [], "about_caller": true}'),
    ("Who am I talking to right now?",
     '{"fields": ["name"], "about_caller": true}',
     '{"fields": [], "about_caller": true}'),
    ("May I have your first and last name?",
     '{"fields": ["name"], "about_caller": true}',
     '{"fields": [], "about_caller": true}'),
    ("When were you born?",
     '{"fields": ["dob"], "about_caller": true}',
     '{"fields": [], "about_caller": true}'),
]


def norm(s: str) -> str:
    return re.sub(r"\s+", " ", s.strip().lower())


def main() -> None:
    v2_texts = {
        norm(json.loads(line)["text"])
        for line in V2_PATH.read_text(encoding="utf-8").splitlines()
        if line.strip()
    }
    autofill_test_texts = {norm(msg) for msg, _, _ in AUTOFILL_TEST_CASES}

    rows = []
    for inp, chosen, rejected in SIMPLIFY_DPO:
        assert norm(inp) not in v2_texts, f"DPO LEAKAGE into prompts_v2.jsonl: {inp}"
        rows.append({
            "task": "simplify",
            "prompt": [
                {"role": "system", "content": SIMPLIFY_SYSTEM_PROMPT},
                {"role": "user", "content": inp},
            ],
            "chosen": chosen,
            "rejected": rejected,
        })

    for inp, chosen, rejected in AUTOFILL_DPO:
        assert norm(inp) not in autofill_test_texts, f"DPO LEAKAGE into autofill TEST_CASES: {inp}"
        rows.append({
            "task": "autofill",
            "prompt": [
                {"role": "system", "content": AUTOFILL_SYSTEM_PROMPT},
                {"role": "user", "content": inp},
            ],
            "chosen": chosen,
            "rejected": rejected,
        })

    with OUT_PATH.open("w", encoding="utf-8") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")

    print(
        f"Built DPO dataset: {len(rows)} pairs "
        f"({len(SIMPLIFY_DPO)} simplify + {len(AUTOFILL_DPO)} autofill), "
        f"0 overlap with held-out benchmarks -> {OUT_PATH}"
    )


if __name__ == "__main__":
    main()
