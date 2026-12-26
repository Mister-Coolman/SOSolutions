#!/usr/bin/env python3
"""Build a safety-audited SFT dataset for Qwen 3 1.7B 911 text simplification.

Combines:
  1. Handcrafted gold pairs covering medical/emergency jargon, semantic-shift traps,
     negations, digits/tag-questions, noisy Deepgram-style ASR, and short prompts.
  2. Audited clean pairs from v1 eval outputs (excluding any verbatim high-FK echoes
     or subtle semantic shifts).

Enforces strict zero overlap with the held-out benchmark evals/prompts_v2.jsonl.
Writes:
  - evals/sft_system_prompt.txt   (compact ~60-token system prompt for fine-tuned model)
  - evals/sft_train.jsonl         (chat-formatted SFT training pairs)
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
V1_RESULTS_PATH = REPO_ROOT / ".verification" / "evals-qwen3-1.7b" / "all_results.jsonl"
SYSTEM_PROMPT_OUT = EVALS_DIR / "sft_system_prompt.txt"
TRAIN_OUT = EVALS_DIR / "sft_train.jsonl"

COMPACT_SYSTEM_PROMPT = (
    "You are a 911 text simplifier. Rewrite the dispatcher's message in simple, "
    "everyday English (3rd-4th grade level). Never answer or reply to it. "
    "Keep all safety details, negations, and numbers (as digits) exact. "
    'Keep questions ending with "?". Return only the rewritten text.'
)

# Handcrafted gold pairs: (input, gold_output, category)
GOLD_PAIRS: list[tuple[str, str, str]] = [
    # --- Medical / clinical jargon -> plain everyday English ---
    ("Does the individual have a known history of anaphylaxis or severe allergic reactions?",
     "Has the person ever had a severe allergic reaction?", "medical_question"),
    ("Are the contractions occurring at regular intervals, and how far apart are they?",
     "Are the labor pains coming on a regular schedule? How many minutes apart are they?", "medical_question"),
    ("Has her amniotic sac ruptured or has her water broken?",
     "Has her water broken?", "medical_question"),
    ("Is the patient currently in a postictal state, confused, or gradually waking up?",
     "Is the person groggy after a seizure, confused, or slowly waking up?", "medical_question"),
    ("Is the patient experiencing acute shortness of breath or audible stridor?",
     "Is the person having sudden trouble breathing or making a loud wheezing sound?", "medical_question"),
    ("Did the victim suffer a syncopal event after standing up rapidly?",
     "Did the person faint after standing up fast?", "medical_question"),
    ("Is the patient currently taking any blood-thinning anticoagulants?",
     "Does the person take any blood thinners?", "medical_question"),
    ("Does the caller have a history of pulmonary disease or heart failure?",
     "Does the person have lung disease or heart failure?", "medical_question"),
    ("Is the person complaining of dizziness, vertigo, or double vision?",
     "Is the person dizzy, spinning, or seeing double?", "medical_question"),
    ("Has the individual taken any sedatives, sleeping pills, or alcohol tonight?",
     "Did the person take sleeping pills, calming drugs, or alcohol tonight?", "medical_question"),
    ("Are there any hives, rash, or swelling in the throat or tongue?",
     "Do they have hives, a rash, or a swollen tongue or throat?", "medical_question"),
    ("Is the patient febrile or shivering with a stiff neck?",
     "Does the person have a fever, chills, or a stiff neck?", "medical_question"),
    ("Is the wound hemorrhaging heavily or just oozing slowly?",
     "Is the cut bleeding heavily or just leaking slowly?", "medical_question"),
    ("Has the patient been vomiting blood or passing dark stools?",
     "Has the person thrown up blood or had dark stools?", "medical_question"),
    ("Does the child have a history of febrile seizures or epilepsy?",
     "Has the child ever had fever seizures or a seizure disorder?", "medical_question"),
    ("Is the person experiencing numbness, tingling, or paralysis on one side?",
     "Is one side of their body numb, tingling, or unable to move?", "medical_question"),
    ("Is the patient's skin pale, clammy, or turning blue around the lips?",
     "Is their skin pale, sweaty, or turning blue around the lips?", "medical_question"),
    ("Did the individual ingest any toxic household cleaners or unknown pills?",
     "Did the person swallow any cleaning products or unknown pills?", "medical_question"),
    ("Is the patient able to speak in full sentences without gasping for air?",
     "Can the person say full sentences without gasping for air?", "medical_question"),
    ("Does the patient use an insulin pump or take diabetes medication?",
     "Does the person use an insulin pump or take diabetes medicine?", "medical_question"),
    ("Has the individual experienced any recent head trauma or loss of consciousness?",
     "Did the person hit their head or pass out recently?", "medical_question"),
    ("Is the patient exhibiting confusion, slurred speech, or a drooping face?",
     "Is the person confused, slurring words, or is one side of their face drooping?", "medical_question"),
    ("Did the bite come from a venomous snake or an unknown animal?",
     "Was the bite from a poisonous snake or an unknown animal?", "medical_question"),
    ("Is the patient experiencing severe abdominal pain or rigidity?",
     "Does the person have bad belly pain or a hard belly?", "medical_question"),
    ("Are the patient's fingers or toes numb, cold, or discolored?",
     "Are their fingers or toes numb, cold, or a strange color?", "medical_question"),
    ("Has the person been exposed to carbon monoxide or chemical fumes?",
     "Did the person breathe in carbon monoxide or chemical fumes?", "medical_question"),
    ("Is the choking person able to cough or make any vocal sounds?",
     "Can the choking person cough or make any sound?", "medical_question"),
    ("Is the patient's breathing labored, shallow, or unusually slow?",
     "Is the person struggling to breathe, or breathing very slowly?", "medical_question"),
    ("Does the patient have a documented allergy to bee stings or antibiotics?",
     "Is the person allergic to bee stings or antibiotics?", "medical_question"),
    ("Is the newborn breathing steadily and crying loudly?",
     "Is the newborn baby breathing steadily and crying loudly?", "medical_question"),
    ("Has the patient received any rescue inhaler puffs or nebulizer treatments?",
     "Has the person used their rescue inhaler or breathing machine?", "medical_question"),
    ("Is the injured leg visibly deformed or is bone protruding through the skin?",
     "Does the hurt leg look bent out of shape, or is bone sticking through the skin?", "medical_question"),
    ("Has the patient complained of pain radiating down the left arm or jaw?",
     "Does the pain spread down their left arm or into their jaw?", "medical_question"),
    ("Is the person having involuntary shaking or rhythmic jerking movements?",
     "Is the person shaking or jerking without control?", "medical_question"),
    ("Did the patient complain of a sudden, blinding headache with light sensitivity?",
     "Did the person get a sudden, severe headache where bright light hurts their eyes?", "medical_question"),
    ("Is there any swelling, redness, or pus draining from the surgical site?",
     "Is the surgery cut swollen, red, or leaking pus?", "medical_question"),
    ("Has the person been underwater, and how long was the submersion?",
     "Was the person underwater? How long were they under?", "medical_question"),
    ("Does the patient have a known cardiac arrhythmia or implanted pacemaker?",
     "Does the person have an irregular heartbeat or a heart pacemaker?", "medical_question"),
    ("Is the elderly person suddenly disoriented or unable to recognize family?",
     "Is the older person suddenly confused or not recognizing family?", "medical_question"),
    ("Has the patient's blood oxygen level dropped on their pulse oximeter?",
     "Did their finger oxygen meter show a low oxygen level?", "medical_question"),

    # --- Scene safety, access, animals, hazards ---
    ("Is the exterior gate secured with a keypad, and what is the access code for responding units?",
     "Is the outside gate locked with a keypad? What is the code for emergency crews?", "safety_location_question"),
    ("Is the downed power line arcing, sparking, or touching any vehicles?",
     "Is the fallen power line shooting sparks or touching any cars?", "safety_location_question"),
    ("Is the stairwell clear of smoke so you can descend safely?",
     "Is the stairway free of smoke so you can go down safely?", "safety_location_question"),
    ("Are there any aggressive animals on the premises that need to be secured?",
     "Are there any mean pets on the property that need to be locked in another room?", "safety_location_question"),
    ("What is the exact street address and apartment or suite number of your emergency?",
     "What is your street address? What is your apartment or suite number?", "safety_location_question"),
    ("Can you describe the suspect's approximate age, height, and outer clothing?",
     "About how old and tall is the suspect? What are they wearing?", "safety_location_question"),
    ("Can you confirm whether anyone in the residence has access to firearms?",
     "Does anyone in the home have a gun?", "safety_location_question"),
    ("Is the commercial building occupied, and which floor are you on?",
     "Are other people in the business building? What floor are you on?", "safety_location_question"),
    ("Is water rising around the building's base or flooding the basement?",
     "Is water rising around the bottom of the building or flooding the basement?", "safety_location_question"),
    ("Are there any submerged electrical cords or downed poles blocking the street?",
     "Are any underwater power cords or fallen poles blocking the road?", "safety_location_question"),
    ("Can you safely exit through a secondary back door or ground-floor window?",
     "Can you safely leave through a back door or first-floor window?", "safety_location_question"),
    ("Is the stairwell pressurized and safe to use for exiting the building?",
     "Is the stairway clear of smoke and safe to leave the building?", "safety_location_question"),
    ("Does everyone on the vessel have a life jacket or flotation gear?",
     "Does everyone on the boat have a life jacket?", "safety_location_question"),
    ("Is the fire still contained to the stove or spreading to the kitchen cabinets?",
     "Is the fire still only on the stove, or is it spreading to the cabinets?", "safety_location_question"),
    ("Is the assailant still inside the building or did they flee in a vehicle?",
     "Is the attacker still inside, or did they leave in a car?", "safety_location_question"),
    ("Are there any hazardous fuel tanks or propane bottles near the fire?",
     "Are there any gas cans or propane tanks near the fire?", "safety_location_question"),
    ("Can you smell natural gas, rotten eggs, or burning wires?",
     "Do you smell gas, rotten eggs, or burning wires?", "safety_location_question"),
    ("Are all residents out of the house, or is someone still trapped inside?",
     "Is everyone out of the house, or is someone still trapped inside?", "safety_location_question"),
    ("Is the vehicle stopped in moving highway traffic or on the shoulder?",
     "Is the car stopped in moving traffic or on the side of the road?", "safety_location_question"),
    ("Is there anyone with limited mobility who needs help getting out?",
     "Is anyone having trouble walking who needs help getting out?", "safety_location_question"),

    # --- Instructions: medical, CPR, AED, EpiPen, burns, lockdown, silence-not-power-off ---
    ("Silence your mobile device completely, including vibration, and remain concealed.",
     "Put your phone on silent, including vibration. Do not turn it off, and stay hidden.", "instruction"),
    ("Place the unconscious, breathing patient in the recovery position on their left side.",
     "Roll the passed-out, breathing person onto their left side.", "instruction"),
    ("Administer the epinephrine auto-injector firmly against the outer mid-thigh through clothing if necessary.",
     "Push the EpiPen (allergy shot) firmly into the outside of their thigh. You can go through clothes if needed.", "instruction"),
    ("Unlock the front entrance and illuminate the exterior porch light for arriving paramedics.",
     "Unlock the front door and turn on the outside porch light for the paramedics.", "instruction"),
    ("Retrieve the automated external defibrillator, power it on, and follow the voice prompts.",
     "Get the AED (heart shock machine) and turn it on. Follow the directions on it.", "instruction"),
    ("Expose the bare chest and attach the adhesive electrode pads exactly as illustrated.",
     "Take off their shirt and stick the AED pads on their bare chest as shown in the picture.", "instruction"),
    ("Stand clear of the patient while the defibrillator analyzes the heart rhythm.",
     "Step back and do not touch the person while the AED checks their heartbeat.", "instruction"),
    ("Apply a commercial tourniquet high and tight above the hemorrhage site until bleeding ceases.",
     "Wrap a tight bleeding band (tourniquet) high above the wound. Tighten it until the bleeding stops.", "instruction"),
    ("Keep your hands visible and follow the officers' verbal commands when they arrive.",
     "Keep your hands where officers can see them. Do what they tell you when they get there.", "instruction"),
    ("Insert the nasal spray tip into one nostril and press the plunger firmly to deliver the dose.",
     "Put the nose spray tip into one nostril and push the button firmly.", "instruction"),
    ("Give five sharp back blows between the shoulder blades, then five abdominal thrusts.",
     "Hit firmly between their shoulder blades 5 times. Then do 5 quick upward pushes on their belly.", "instruction"),
    ("Irrigate the chemical burn immediately with cool running water.",
     "Rinse the chemical burn right away with cool running water.", "instruction"),
    ("Evacuate the building immediately and wait across the street away from the smoke.",
     "Leave the building right now. Wait across the street away from the smoke.", "instruction"),
    ("Wrap the amputated toe in a damp clean cloth, put it in a sealed bag, and set it on ice.",
     "Wrap the cut-off toe in a wet clean cloth. Put it in a closed bag and place it on ice.", "instruction"),
    ("Rinse the thermal burn under cool tap water to stop the skin from burning deeper.",
     "Run cool tap water over the heat burn to cool the skin.", "instruction"),
    ("Help the patient use their prescribed asthma rescue inhaler.",
     "Help the person use their asthma rescue inhaler.", "instruction"),
    ("Check responsiveness by tapping their shoulder bone firmly and calling their name.",
     "Tap their shoulder bone firmly and call their name to see if they wake up.", "instruction"),
    ("Tilt the unconscious victim's head back gently and lift the chin to open the airway.",
     "Gently tilt the passed-out person's head back and lift their chin so air can get in.", "instruction"),
    ("Lay the patient supine on a hard flat floor and start chest compressions right away.",
     "Lay the person flat on their back on a hard floor. Start pushing hard and fast on the center of their chest.", "instruction"),
    ("Put the center of your palm on the sternum and push straight down hard and fast.",
     "Put the heel of your hand on the center of their chest bone. Push straight down hard and fast.", "instruction"),
    ("Lock the aggressive dog in a separate room before paramedics come inside.",
     "Put the mean dog in another closed room before paramedics come in.", "instruction"),
    ("Loosen any tight collars or restrictive clothing around their neck and chest.",
     "Loosen any tight clothes around their neck and chest.", "instruction"),
    ("Lock the door, extinguish the lights, and stay quietly out of view.",
     "Lock the door, turn off the lights, and stay hidden.", "instruction"),
    ("Give the awake diabetic person fruit juice or sugar tablets if they can swallow.",
     "If the diabetic person is awake and can swallow, give them fruit juice or sugar tablets.", "instruction"),
    ("Cover the open wound with a clean sterile cloth without pushing anything back inside.",
     "Cover the open wound with a clean cloth. Do not push anything back inside.", "instruction"),
    ("Keep the broken arm immobilized in the same position you found it.",
     "Keep the broken arm still in the exact position you found it.", "instruction"),
    ("Activate your car's hazard lights and keep your seatbelt buckled.",
     "Turn on your car's flashing hazard lights and keep your seatbelt on.", "instruction"),
    ("Lay the faint person flat on their back with their legs slightly elevated.",
     "Lay the faint person flat on their back and lift their legs up a little.", "instruction"),
    ("Gather all prescription medicine bottles so paramedics can see what they take.",
     "Collect all their medicine bottles so paramedics can see what they take.", "instruction"),
    ("Stay low under the smoke and crawl to the nearest clear exit.",
     "Stay low under the smoke and crawl to the closest clear exit.", "instruction"),

    # --- Critical negations / prohibitions ---
    ("Do not apply ice, butter, ointments, or home remedies directly to a severe burn.",
     "Do not put ice, butter, creams, or home remedies on a bad burn.", "negation_prohibition"),
    ("Do not remove the original soaked gauze; place additional clean cloths directly on top.",
     "Do not take off the bloody bandage. Put more clean cloths right on top.", "negation_prohibition"),
    ("Do not stop chest compressions until the defibrillator tells you to stand clear.",
     "Do not stop pushing on the chest until the AED tells you to step back.", "negation_prohibition"),
    ("Do not administer a second dose of epinephrine unless symptoms get worse and I tell you to.",
     "Do not give a second EpiPen (allergy shot) unless symptoms get worse and I tell you to.", "negation_prohibition"),
    ("Do not cut the umbilical cord before paramedics arrive with sterile tools.",
     "Do not cut the baby's cord before paramedics arrive with clean tools.", "negation_prohibition"),
    ("Never leave a young child unattended near water.",
     "Never leave a young child alone near water.", "negation_prohibition"),
    ("Do not flip light switches or ignite any flames if you smell natural gas.",
     "Do not touch light switches or light any flames if you smell gas.", "negation_prohibition"),
    ("Never try to extract an impaled knife or metal rod from the body.",
     "Never pull out a knife or object stuck in the body.", "negation_prohibition"),
    ("Do not reposition the fall victim's neck or spine unless they are in immediate danger.",
     "Do not move the fallen person's neck or back unless they are in danger right now.", "negation_prohibition"),
    ("Never induce vomiting if someone swallowed bleach or drain cleaner.",
     "Never make them throw up if they swallowed bleach or drain cleaner.", "negation_prohibition"),
    ("Do not re-enter the burning house for pets or personal items.",
     "Do not go back into the burning house for pets or things.", "negation_prohibition"),
    ("Do not hold down or restrain someone while they are convulsing.",
     "Do not hold the person down while they are having a seizure.", "negation_prohibition"),
    ("Do not alter or clean up anything at the scene before police arrive.",
     "Do not move or clean up anything before police get there.", "negation_prohibition"),
    ("Never confront or pursue the suspect yourself.",
     "Never go after or fight the suspect yourself.", "negation_prohibition"),
    ("Do not disconnect this call even if you have to stay silent.",
     "Do not hang up this call even if you must stay quiet.", "negation_prohibition"),
    ("Do not turn off your phone while hiding; only put it on silent.",
     "Do not turn off your phone while hiding. Only put it on silent.", "negation_prohibition"),
    ("Do not give food or water to someone who is drowsy or may need surgery.",
     "Do not give food or water to someone who is sleepy or may need surgery.", "negation_prohibition"),
    ("Do not put anything in the person's mouth during a seizure.",
     "Do not put anything in their mouth during a seizure.", "negation_prohibition"),
    ("Never touch someone who is still touching a live power wire.",
     "Never touch someone who is still touching a live power wire.", "negation_prohibition"),
    ("Do not pull off a bike helmet unless the person stops breathing.",
     "Do not take off their helmet unless they stop breathing.", "negation_prohibition"),

    # --- Numbers, dosages, addresses, ETAs, tag questions ---
    ("Police units are 2 blocks away on 5th Street and Main.",
     "Police are 2 blocks away at 5th Street and Main.", "numbers_timing"),
    ("You are near Mile Marker 118 on Interstate 95 northbound, right?",
     "Are you near Mile Marker 118 on Interstate 95 going north?", "numbers_timing"),
    ("You are stopped near Exit 23 on Interstate 90 eastbound, right?",
     "Are you stopped near Exit 23 on Interstate 90 going east?", "numbers_timing"),
    ("The suspect car was a black sedan heading west on Route 7, right?",
     "Was the suspect's car a black sedan going west on Route 7?", "numbers_timing"),
    ("You have 4 people inside the house including 1 child, correct?",
     "Are there 4 people inside the house, including 1 child?", "numbers_timing"),
    ("Confirming your address is 512 Maple Avenue, Apartment 3A, correct?",
     "Is your address 512 Maple Avenue, Apartment 3A?", "numbers_timing"),
    ("Your callback phone number is 518-555-0142, right?",
     "Is your callback phone number 518-555-0142?", "numbers_timing"),
    ("The building gate code is #3910, right?",
     "Is the building gate code #3910?", "numbers_timing"),
    ("Push at 100 to 120 beats per minute and at least 2 inches deep.",
     "Push 100 to 120 times a minute, at least 2 inches deep.", "numbers_timing"),
    ("Hold cool running water on the burn for 15 to 20 minutes.",
     "Run cool water over the burn for 15 to 20 minutes.", "numbers_timing"),
    ("Wait 3 minutes after the first dose; if they still do not breathe, give 1 more 4 mg spray.",
     "Wait 3 minutes after the first spray. If they still do not breathe, give 1 more 4 mg spray.", "numbers_timing"),
    ("Ambulance 9 is 4 minutes away from 210 River Road, Unit 5B.",
     "Ambulance 9 is 4 minutes away from 210 River Road, Unit 5B.", "numbers_timing"),
    ("Give 1 chewable 325 mg aspirin if they are awake and not allergic.",
     "Give 1 chewable 325 mg aspirin if they are awake and not allergic.", "numbers_timing"),
    ("Hold the EpiPen against the outer thigh for 3 full seconds.",
     "Hold the EpiPen against the outside of the thigh for 3 seconds.", "numbers_timing"),
    ("Check their breathing every 60 seconds until paramedics arrive.",
     "Check their breathing every 60 seconds until paramedics get there.", "numbers_timing"),
    ("Did they swallow 2 pills or 6 pills of the 200 mg medicine?",
     "Did they swallow 2 pills or 6 pills of the 200 mg medicine?", "numbers_timing"),
    ("Stay at least 30 feet away from the fallen power wire.",
     "Stay at least 30 feet back from the fallen power wire.", "numbers_timing"),
    ("Press 2 fingers about 1.5 inches deep on the center of the baby's chest.",
     "Press 2 fingers about 1.5 inches deep on the center of the baby's chest.", "numbers_timing"),
    ("You smelled smoke on the 2nd floor near Room 214, right?",
     "Did you smell smoke on the 2nd floor near Room 214?", "numbers_timing"),
    ("Paramedics are 5 minutes out from 902 Cedar Lane.",
     "Paramedics are 5 minutes away from 902 Cedar Lane.", "numbers_timing"),

    # --- Noisy unpunctuated Deepgram-style ASR ---
    ("Nine one one what's the address of your emergency",
     "911: What is the address of your emergency?", "noisy_asr"),
    ("Nine one one what is your emergency",
     "911: What is your emergency?", "noisy_asr"),
    ("Nine one one police fire or ambulance what do you need",
     "911: Do you need police, fire, or an ambulance?", "noisy_asr"),
    ("Um can you check if she's awake like tap her shoulder and shout her name",
     "Can you tap her shoulder and call her name to see if she is awake?", "noisy_asr"),
    ("Okay great keep pressing on the wound just like that don't stop till EMS takes over",
     "Keep pressing on the wound like that. Do not stop until paramedics take over.", "noisy_asr"),
    ("Uh okay ma'am stay on the line with me is he breathing right now",
     "Stay on the line with me. Is he breathing right now?", "noisy_asr"),
    ("All right um I've got fire and EMS on the way don't hang up okay",
     "Fire and paramedics are on the way. Do not hang up.", "noisy_asr"),
    ("Wait uh tell me again what street you're on and what's the apartment number",
     "What street are you on? What is your apartment number?", "noisy_asr"),
    ("Um can you check if the front door is unlocked and turn on the porch light",
     "Can you check if the front door is unlocked and turn on the porch light?", "noisy_asr"),
    ("Sir sir can you hear me is anyone else hurt in the house",
     "Can you hear me? Is anyone else hurt in the house?", "noisy_asr"),
    ("Uh does she have any allergies or take any daily meds",
     "Does she have any allergies or take any daily medicines?", "noisy_asr"),
    ("Okay listen to me don't move him just keep him warm till they get there",
     "Do not move him. Keep him warm until help gets there.", "noisy_asr"),
    ("All right uh stay quiet mute your phone don't power it off",
     "Stay quiet. Put your phone on silent and do not turn it off.", "noisy_asr"),
    ("Sorry you broke up what's the nearest cross street by you",
     "Sorry, your message cut out. What is the closest cross street?", "noisy_asr"),
    ("Okay ambulance is pulling up outside can someone go wave to them",
     "The ambulance is outside now. Can someone wave to them?", "noisy_asr"),

    # --- Short / polite questions / traps (preserve ? and never answer) ---
    ("Can you wave to the paramedics?",
     "Can you wave to the paramedics?", "trap_or_short"),
    ("Can you unlock the door for us?",
     "Can you unlock the door for us?", "trap_or_short"),
    ("Can you tell me what happened?",
     "Can you tell me what happened?", "trap_or_short"),
    ("Can you hear the fire trucks?",
     "Can you hear the fire trucks?", "trap_or_short"),
    ("Are you in a safe place?",
     "Are you in a safe place?", "trap_or_short"),
    ("Is the person awake?",
     "Is the person awake?", "trap_or_short"),
    ("Do not hang up the phone.",
     "Do not hang up.", "trap_or_short"),
    ("Keep pushing hard and fast.",
     "Keep pushing hard and fast.", "trap_or_short"),
    ("Stay right where you are.",
     "Stay where you are.", "trap_or_short"),
    ("What is your date of birth?",
     "What is your date of birth?", "trap_or_short"),

    # --- Safety overrides for subtle bad v1 harvested outputs ---
    ("Place a clean cloth over the wound and maintain continuous pressure without releasing.",
     "Put a clean cloth on the cut and keep pressing down firmly without letting go.", "instruction"),
    ("Do not hang up the phone until I confirm that responders are with you.",
     "Do not hang up the phone until I tell you responders are with you.", "negation_prohibition"),
]

# Disjoint Medical History autofill classification pairs: (dispatcher_msg, fields, about_caller)
AUTOFILL_SFT_PAIRS: list[tuple[str, list[str], bool]] = [
    # Caller single-field
    ("Can I get your first and last name?", ["name"], True),
    ("Tell me your name please.", ["name"], True),
    ("May I have your name for the report?", ["name"], True),
    ("Who am I talking to right now?", ["name"], True),
    ("What is your birthday or date of birth?", ["dob"], True),
    ("When were you born?", ["dob"], True),
    ("Can you verify your date of birth for paramedics?", ["dob"], True),
    ("How old are you, or what is your date of birth?", ["dob"], True),
    ("What phone number can I call you back at if we get cut off?", ["phone"], True),
    ("What is your callback number in case this call drops?", ["phone"], True),
    ("Give me a good phone number to reach you back.", ["phone"], True),
    ("What is your cell phone number?", ["phone"], True),
    ("What street address are you calling from right now?", ["address"], True),
    ("Tell me your exact location or home address.", ["address"], True),
    ("What is your house number and street name?", ["address"], True),
    ("Nine one one what's your address and apartment number", ["address"], True),
    ("What prescriptions are you taking right now?", ["medications"], True),
    ("Uh what prescriptions are you currently taking every day", ["medications"], True),
    ("Are you on any regular medicines or inhalers?", ["medications"], True),
    ("Do you take insulin, blood thinners, or heart pills?", ["medications"], True),
    ("List any medications you take for the ambulance crew.", ["medications"], True),
    ("Are you allergic to any medicines, foods, or bee stings?", ["allergies"], True),
    ("Do you have any known drug allergies?", ["allergies"], True),
    ("Any severe allergies we should tell the paramedics?", ["allergies"], True),
    ("Do you have any chronic health conditions like asthma or high blood pressure?", ["illnesses"], True),
    ("Do you have a history of heart disease, seizures, or diabetes?", ["illnesses"], True),
    ("Tell me about any ongoing medical conditions or illnesses you have.", ["illnesses"], True),
    ("Do you have any past medical history the EMTs should know about?", ["illnesses"], True),
    ("Are you diagnosed with epilepsy, COPD, or kidney disease?", ["illnesses"], True),
    # Caller multi-field
    ("Can you give me your name and your date of birth?", ["name", "dob"], True),
    ("What is your full name and the best callback phone number?", ["name", "phone"], True),
    ("Do you have any drug allergies and what medicines do you take?", ["allergies", "medications"], True),
    ("Tell me your medical conditions, allergies, and current medications.", ["illnesses", "allergies", "medications"], True),
    ("Confirm your home address and callback number for me.", ["address", "phone"], True),
    ("What is your name, address, and date of birth?", ["name", "address", "dob"], True),
    # Bystander / third-party questions (about_caller MUST be False)
    ("What prescriptions does she take daily?", ["medications"], False),
    ("What is his full name and birthday?", ["name", "dob"], False),
    ("Does your son have any food or drug allergies?", ["allergies"], False),
    ("Does the victim have any medical conditions or illnesses?", ["illnesses"], False),
    ("Is the patient allergic to any medications?", ["allergies"], False),
    ("What daily medicines does your husband take?", ["medications"], False),
    ("Does the elderly woman have heart disease or diabetes?", ["illnesses"], False),
    ("Can you tell me the injured person's name and date of birth?", ["name", "dob"], False),
    ("Does the baby have any known medical problems?", ["illnesses"], False),
    ("What medications and allergies does the patient have?", ["medications", "allergies"], False),
    ("Does your mother take any blood thinners or heart pills?", ["medications"], False),
    ("Is the unconscious man diabetic or allergic to anything?", ["illnesses", "allergies"], False),
    ("What is the child's name and date of birth?", ["name", "dob"], False),
    ("Does your daughter have asthma or any allergies?", ["illnesses", "allergies"], False),
    ("Is he allergic to penicillin or latex?", ["allergies"], False),
    ("What is her callback phone number?", ["phone"], False),
    ("Does she have a history of seizures or stroke?", ["illnesses"], False),
    ("Has the patient been prescribed an EpiPen or rescue inhaler?", ["medications"], False),
    # Non-profile questions & instructions (fields MUST be [])
    ("Check if the person is awake and breathing.", [], False),
    ("Roll him onto his left side right now.", [], False),
    ("Stay inside and lock the front door.", [], True),
    ("Is the fire spreading to the upstairs rooms?", [], True),
    ("Push hard and fast on the center of the chest.", [], True),
    ("Do not give him anything to eat or drink.", [], False),
    ("How long ago did the chest pain start?", [], True),
    ("Turn on your outside porch light so paramedics can see your house.", [], True),
    ("Are there any weapons in the house?", [], True),
    ("Stay on the line with me until police arrive.", [], True),
    ("Is the power line sparking or touching any cars?", [], True),
    ("Can you smell natural gas or smoke?", [], True),
    ("Put the dog in another closed room.", [], True),
    ("Do not pull the knife out of the wound.", [], True),
    ("Wave to the ambulance when you see the flashing lights.", [], True),
]

# Known subtle bad v1 outputs to exclude from automatic v1 harvesting
EXCLUDE_V1_IDS = {
    "instruction-099",            # "Silence" -> "Turn off your phone"
    "safety_location_question-061",  # "secured" -> "kept safe"
    "medical_question-012",       # "postictal" -> "awake"
    "instruction-117",            # verbatim high-FK echo
    "safety_location_question-046",  # verbatim high-FK echo
    "instruction-092",            # awkward "tighten it tightly"
    "instruction-107",            # dropped "Retrieve", kept defibrillator
}


def norm(s: str) -> str:
    return re.sub(r"\s+", " ", s.strip().lower())


def main() -> None:
    v2_texts = {
        norm(json.loads(line)["text"])
        for line in V2_PATH.read_text(encoding="utf-8").splitlines()
        if line.strip()
    }

    pairs: list[dict] = []
    seen_inputs: set[str] = set()

    # 1. Add all handcrafted gold pairs first (highest priority)
    for inp, out, cat in GOLD_PAIRS:
        k = norm(inp)
        assert k not in v2_texts, f"LEAKAGE into prompts_v2.jsonl: {inp}"
        if k in seen_inputs:
            continue
        seen_inputs.add(k)
        pairs.append({"category": cat, "source": "gold", "input": inp, "output": out})

    # 2. Harvest clean, verified passing pairs from v1 Qwen3 eval
    v1_added = 0
    if V1_RESULTS_PATH.exists():
        for line in V1_RESULTS_PATH.read_text(encoding="utf-8").splitlines():
            if not line.strip():
                continue
            r = json.loads(line)
            if r["id"] in EXCLUDE_V1_IDS:
                continue
            if r["issues"]:
                continue
            # Skip high-FK outputs or verbatim copies of long inputs
            if r["fk_output"] > 6.5:
                continue
            if r["fk_input"] >= 6.0 and r["fk_output"] >= r["fk_input"]:
                continue
            k = norm(r["input"])
            assert k not in v2_texts, f"LEAKAGE into prompts_v2.jsonl: {r['input']}"
            if k in seen_inputs:
                continue
            seen_inputs.add(k)
            pairs.append({
                "category": r["category"],
                "source": "v1_clean",
                "input": r["input"],
                "output": r["output"],
            })
            v1_added += 1

    SYSTEM_PROMPT_OUT.write_text(COMPACT_SYSTEM_PROMPT + "\n", encoding="utf-8")

    autofill_test_texts = {norm(msg) for msg, _, _ in AUTOFILL_TEST_CASES}
    autofill_records = []
    for msg, fields, about_caller in AUTOFILL_SFT_PAIRS:
        assert norm(msg) not in autofill_test_texts, f"LEAKAGE into autofill TEST_CASES: {msg}"
        out_json = json.dumps({"fields": fields, "about_caller": about_caller})
        autofill_records.append({
            "category": "medical_autofill",
            "source": "autofill_gold",
            "messages": [
                {"role": "system", "content": AUTOFILL_SYSTEM_PROMPT},
                {"role": "user", "content": msg},
                {"role": "assistant", "content": out_json},
            ],
        })

    with TRAIN_OUT.open("w", encoding="utf-8") as f:
        for p in pairs:
            record = {
                "category": p["category"],
                "source": p["source"],
                "messages": [
                    {"role": "system", "content": COMPACT_SYSTEM_PROMPT},
                    {"role": "user", "content": p["input"]},
                    {"role": "assistant", "content": p["output"]},
                ],
            }
            f.write(json.dumps(record, ensure_ascii=False) + "\n")
        for rec in autofill_records:
            f.write(json.dumps(rec, ensure_ascii=False) + "\n")

    print(
        f"Built multi-task SFT dataset: {len(pairs) + len(autofill_records)} total pairs "
        f"({len(pairs) - v1_added} simplify_gold + {v1_added} v1_clean + {len(autofill_records)} autofill_gold), "
        f"0 overlap with held-out benchmarks"
    )
    print(f"Wrote {SYSTEM_PROMPT_OUT} and {TRAIN_OUT}")


if __name__ == "__main__":
    main()
