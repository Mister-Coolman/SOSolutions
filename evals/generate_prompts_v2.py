#!/usr/bin/env python3
"""Generate a brand-new, held-out 250-prompt 911 dispatcher eval suite (v2).

Disjoint from evals/prompts.jsonl so prompt A/B tests and future LoRA/SFT checkpoints
are evaluated without overfitting to the original 250 prompts.

Categories (250 total):
  - medical_question (45)
  - safety_location_question (35)
  - instruction (40)
  - negation_prohibition (35)
  - numbers_timing (35)
  - noisy_asr (30)
  - trap_or_short (30)
"""
from __future__ import annotations

import json
from pathlib import Path

OUT_PATH = Path(__file__).resolve().parent / "prompts_v2.jsonl"
V1_PATH = Path(__file__).resolve().parent / "prompts.jsonl"

# (text, is_question, has_negation, must_keep_numbers, avoid_jargon, forbidden_phrases)
MEDICAL_QUESTIONS = [
    ("Is the patient exhibiting facial asymmetry, arm weakness, or slurred speech?", True, False, [], ["asymmetry", "exhibiting"], []),
    ("Did the individual experience a syncopal episode or sudden loss of consciousness?", True, False, [], ["syncopal"], []),
    ("Is the child displaying signs of respiratory distress such as rib retractions or nasal flaring?", True, False, [], ["respiratory distress", "retractions"], []),
    ("Has the patient been diagnosed with insulin-dependent diabetes or hypoglycemia?", True, False, [], ["hypoglycemia"], []),
    ("Are the patient's extremities cyanotic, mottled, or unusually cold to the touch?", True, False, [], ["extremities", "cyanotic", "mottled"], []),
    ("Did the caller witness a tonic-clonic seizure, and how long did the convulsions persist?", True, False, [], ["tonic-clonic", "convulsions"], []),
    ("Is the patient experiencing acute dyspnea or audible wheezing on exhalation?", True, False, [], ["dyspnea", "exhalation"], []),
    ("Has the individual sustained any blunt-force trauma to the cranium or cervical spine?", True, False, [], ["cranium", "cervical"], []),
    ("Is there any purulent drainage, erythema, or rapidly spreading edema around the wound?", True, False, [], ["purulent", "erythema", "edema"], []),
    ("Does the patient complain of diaphoresis, nausea, or pain radiating into the mandible?", True, False, [], ["diaphoresis", "mandible"], []),
    ("Has the pregnant patient experienced vaginal hemorrhage or severe abdominal cramping?", True, False, [], ["hemorrhage"], []),
    ("Is the patient currently taking anticoagulants such as warfarin or apixaban?", True, False, [], ["anticoagulants"], []),
    ("Are the patient's pupils pinpoint, dilated, or unequal in diameter?", True, False, [], ["diameter"], []),
    ("Did the victim accidentally aspirate vomit or a foreign object into the airway?", True, False, [], ["aspirate"], []),
    ("Is the individual febrile, lethargic, or exhibiting nuchal rigidity?", True, False, [], ["febrile", "lethargic", "nuchal rigidity"], []),
    ("Has the patient received any doses of intranasal naloxone prior to our call?", True, False, [], ["intranasal"], []),
    ("Is the patient's pulse rapid and thready, or slow and irregular?", True, False, [], ["thready"], []),
    ("Does the patient suffer from chronic obstructive pulmonary disease or congestive heart failure?", True, False, [], ["pulmonary"], []),
    ("Is there an obvious deformity, crepitus, or open fracture of the femur?", True, False, [], ["crepitus", "femur"], []),
    ("Has the patient had recent surgical intervention or prolonged immobilization?", True, False, [], ["immobilization"], []),
    ("Is the person experiencing auditory hallucinations, severe agitation, or suicidal ideation?", True, False, [], ["ideation"], []),
    ("Did the burn involve the face, airway, hands, or circumferential areas of a limb?", True, False, [], ["circumferential"], []),
    ("Is the infant producing wet diapers and able to tolerate oral fluids?", True, False, [], ["tolerate"], []),
    ("Has the patient experienced hematemesis or dark, tarry stools today?", True, False, [], ["hematemesis"], []),
    ("Is the person experiencing vertigo, diplopia, or sudden loss of balance?", True, False, [], ["vertigo", "diplopia"], []),
    ("Does the patient have an implanted cardiac pacemaker or internal defibrillator?", True, False, [], [], []),
    ("Is the wound actively spurting bright red arterial blood or oozing slowly?", True, False, [], ["arterial"], []),
    ("Has the individual been exposed to extreme ambient heat or prolonged cold?", True, False, [], ["ambient"], []),
    ("Is the patient currently experiencing bronchospasm that is unresponsive to their rescue inhaler?", True, False, [], ["bronchospasm"], []),
    ("Did the patient lose bowel or bladder control during the episode?", True, False, [], [], []),
    ("Is the patient's abdomen rigid, distended, or exquisitely tender upon palpation?", True, False, [], ["distended", "palpation"], []),
    ("Has the individual recently been bitten by a venomous reptile or stray mammal?", True, False, [], ["venomous"], []),
    ("Is the patient complaining of photophobia and the worst headache of their life?", True, False, [], ["photophobia"], []),
    ("Are there any visible hives, urticaria, or swelling of the tongue and pharynx?", True, False, [], ["urticaria", "pharynx"], []),
    ("Has the patient experienced unilateral leg swelling or sudden pleuritic chest pain?", True, False, [], ["unilateral", "pleuritic"], []),
    ("Is the elderly patient newly delirious or unable to recognize familiar family members?", True, False, [], ["delirious"], []),
    ("Did the person suffer an electrical shock with visible entry or exit burns?", True, False, [], [], []),
    ("Is the patient currently experiencing tremors, confusion, or profuse perspiration?", True, False, [], ["perspiration"], []),
    ("Has the individual consumed a significant quantity of alcohol alongside sedatives?", True, False, [], ["sedatives"], []),
    ("Is the choking victim still able to cough forcefully or vocalize?", True, False, [], ["vocalize"], []),
    ("Does the patient have a documented allergy to latex, penicillin, or sulfa drugs?", True, False, [], ["documented"], []),
    ("Is the newborn crying vigorously and moving all four limbs symmetrically?", True, False, [], ["vigorously", "symmetrically"], []),
    ("Has the patient's oxygen saturation dropped below their baseline reading?", True, False, [], ["saturation"], []),
    ("Is the individual experiencing severe flank pain radiating toward the groin?", True, False, [], ["flank"], []),
    ("Did the patient experience a near-drowning submersion, and for how long were they underwater?", True, False, [], ["submersion"], []),
]

SAFETY_LOCATION_QUESTIONS = [
    ("Are you currently inside a secure, lockable room away from the intruder?", True, False, [], [], []),
    ("Can you detect the odor of natural gas, sulfur, or burning insulation?", True, False, [], ["odor"], []),
    ("Is the vehicle still positioned in active lanes of highway traffic?", True, False, [], ["positioned"], []),
    ("Are there any hazardous materials, propane cylinders, or fuel cans near the flames?", True, False, [], ["hazardous", "cylinders"], []),
    ("Which floor and wing of the commercial building are you currently located in?", True, False, [], ["commercial"], []),
    ("Is the assailant still on the premises, or did they depart on foot or by vehicle?", True, False, [], ["assailant", "premises", "depart"], []),
    ("Are there any unrestrained guard dogs on the property that responders should know about?", True, False, [], ["unrestrained"], [r"\bkept safe\b", r"\bkeep them safe\b"]),
    ("Is the floodwater rising rapidly around the foundation or entering the lower level?", True, False, [], ["foundation"], []),
    ("Can you see any visible flames, dense black smoke, or structural collapse?", True, False, [], ["structural"], []),
    ("What is the nearest cross street or prominent landmark to your current location?", True, False, [], ["prominent"], []),
    ("Are all occupants accounted for, or is anyone still trapped inside the residence?", True, False, [], ["occupants", "residence"], []),
    ("Is the elevator car stalled between floors, and is the emergency intercom functional?", True, False, [], ["functional"], []),
    ("Did the suspect display a firearm, bladed weapon, or blunt object?", True, False, [], ["firearm", "bladed"], []),
    ("Are there any downed utility poles or submerged power cables blocking the roadway?", True, False, [], ["submerged"], []),
    ("Is the garage door accessible from the rear alley or only from the main thoroughfare?", True, False, [], ["thoroughfare"], []),
    ("Are you able to safely evacuate via the secondary rear exit?", True, False, [], ["evacuate", "secondary"], []),
    ("Is the carbon monoxide alarm emitting four rapid beeps or a single low-battery chirp?", True, False, [], ["emitting"], []),
    ("How many vehicles were involved in the collision, and is anyone pinned inside?", True, False, [], ["collision"], []),
    ("Can you describe the suspect's approximate height, build, and outer garments?", True, False, [], ["garments"], []),
    ("Is there a security guard or receptionist stationed at the main lobby entrance?", True, False, [], ["stationed"], []),
    ("Are you in an underground parking structure where cellular reception may degrade?", True, False, [], ["degrade"], []),
    ("Did the chemical spill occur inside an enclosed area with limited ventilation?", True, False, [], ["ventilation"], []),
    ("Is the stairwell pressurized and clear enough for you to exit to street level?", True, False, [], ["pressurized"], []),
    ("Are there any children, elderly residents, or mobility-impaired individuals requiring evacuation assistance?", True, False, [], ["mobility-impaired"], []),
    ("Which direction was the fleeing sedan traveling when you last observed it?", True, False, [], ["observed"], []),
    ("Is the front deadbolt unlocked so paramedics can gain immediate entry?", True, False, [], [], []),
    ("Are you currently sheltered inside a basement or interior windowless bathroom during the tornado warning?", True, False, [], ["interior"], []),
    ("Is the tree limb resting on the roof, blocking the driveway, or entangling overhead wires?", True, False, [], ["entangling"], []),
    ("Can you confirm whether the domestic dispute involves any weapons in the household?", True, False, [], ["dispute"], []),
    ("Is the industrial machinery completely powered down and locked out?", True, False, [], [], []),
    ("Are bystanders keeping a safe perimeter around the overturned tanker truck?", True, False, [], ["perimeter"], []),
    ("Is the boat taking on water, and does every passenger have a personal flotation device?", True, False, [], ["flotation"], []),
    ("Can you see a milepost number or highway exit sign from your stopped vehicle?", True, False, [], [], []),
    ("Is the fire confined to a single kitchen appliance or spreading to the cabinetry?", True, False, [], ["confined", "cabinetry"], []),
    ("Are you safe to speak openly right now, or do you need to answer with yes or no only?", True, False, [], [], []),
]

INSTRUCTIONS = [
    ("Place your phone on silent mode, including vibration, without turning it off, and stay hidden.", False, True, [], [], [r"\bturn off your phone\b", r"\bpower off your phone\b", r"\bshut off your phone\b"]),
    ("Insert the naloxone nasal spray nozzle into one nostril and press the plunger firmly.", False, False, [], ["plunger"], []),
    ("Position the patient supine on a firm, flat surface and begin chest compressions immediately.", False, False, [], ["supine"], []),
    ("Deliver five firm back blows between the shoulder blades followed by five abdominal thrusts.", False, False, [], ["abdominal thrusts"], []),
    ("Maintain continuous direct pressure over the bleeding wound using a clean cloth or bandage.", False, False, [], ["continuous"], []),
    ("Irrigate the chemical splash from the affected eye with lukewarm running water right away.", False, False, [], ["irrigate"], []),
    ("Cushion the seizing person's head with a folded jacket and clear nearby hard furniture.", False, False, [], [], []),
    ("Loosen any restrictive clothing around the patient's neck and chest to ease breathing.", False, False, [], ["restrictive"], []),
    ("Evacuate everyone from the structure immediately and assemble across the street upwind.", False, False, [], ["evacuate", "structure"], []),
    ("Lock and barricade the classroom door, extinguish the lights, and stay out of sight.", False, False, [], ["extinguish"], []),
    ("Assist the conscious hypoglycemic patient in consuming fruit juice or glucose tablets.", False, False, [], ["hypoglycemic", "consuming"], []),
    ("Wrap the amputated finger in damp gauze, seal it in a plastic bag, and place it on ice.", False, False, [], ["amputated"], []),
    ("Have the patient sit upright and lean slightly forward while pinching the soft part of the nose.", False, False, [], [], []),
    ("Move the overheated worker to a shaded area and apply cool wet towels to the neck and armpits.", False, False, [], [], []),
    ("Cover the open abdominal wound with a moist sterile dressing without pushing organs back in.", False, True, [], ["sterile"], []),
    ("Keep the fractured limb completely immobilized in the exact position you found it.", False, False, [], ["immobilized"], []),
    ("Secure any aggressive pets in a separate closed room before paramedics enter the house.", False, False, [], [], [r"\bkeep them safe\b", r"\bkept safe\b"]),
    ("Activate your vehicle's hazard lights and remain belted inside until traffic control arrives.", False, False, [], ["activate"], []),
    ("Hold the infant face down along your forearm with the head lower than the chest.", False, False, [], [], []),
    ("Press the firm heel of one hand on the center of the sternum and push hard and fast.", False, False, [], ["sternum"], []),
    ("Rinse the thermal burn under cool running tap water to reduce tissue damage.", False, False, [], ["thermal"], []),
    ("Collect the patient's current medication list and photo identification for arriving EMS.", False, False, [], [], []),
    ("Drop below the dense smoke ceiling and crawl along the hallway wall to the nearest safe exit.", False, False, [], [], []),
    ("Close the bedroom door tightly and stuff wet towels along the bottom gap to block smoke.", False, False, [], [], []),
    ("Help the asthma patient take slow puffs from their prescribed rescue inhaler.", False, False, [], ["prescribed"], []),
    ("Keep the newborn warm by drying them gently and placing them skin-to-skin on the mother's chest.", False, False, [], [], []),
    ("Check the person's responsiveness by tapping their collarbone firmly and shouting their name.", False, False, [], ["responsiveness", "collarbone"], []),
    ("Turn on the exterior porch light and have someone flag down the ambulance at the curb.", False, False, [], ["exterior"], []),
    ("Place the conscious person experiencing faintness flat on their back with their legs slightly elevated.", False, False, [], ["elevated"], []),
    ("Use a dry wooden broom handle to separate the victim only after the main breaker is shut off.", False, False, [], [], []),
    ("Support the pregnant woman on her left side with a pillow behind her back.", False, False, [], [], []),
    ("Keep the chemical container nearby so paramedics can read the exact ingredients on the label.", False, False, [], [], []),
    ("Move all uninjured passengers behind the highway guardrail well away from oncoming traffic.", False, False, [], [], []),
    ("Check whether the person's chest rises and falls normally while you count their breaths.", False, False, [], [], []),
    ("Leave the apartment immediately via the stairs and wait outside near the main street sign.", False, False, [], [], []),
    ("Apply a clean dry bandage loosely over the eye injury without pressing on the eyeball.", False, True, [], [], []),
    ("Tilt the unconscious patient's head back gently and lift the chin to open the airway.", False, False, [], ["unconscious"], []),
    ("Keep the bite victim calm and still with the bitten limb resting at or below heart level.", False, False, [], [], []),
    ("Read the exact medication name and strength printed on the prescription bottle label.", False, False, [], [], []),
    ("Stay on the line with me until the police officers knock and identify themselves.", False, False, [], [], []),
]

NEGATION_PROHIBITIONS = [
    ("Do not flip any light switches, unplug appliances, or ignite a flame if you smell gas.", False, True, [], ["ignite"], []),
    ("Never attempt to extract an impaled object from the patient's chest or abdomen.", False, True, [], ["extract", "impaled"], []),
    ("Do not place spoons, fingers, or any objects inside the person's mouth during a seizure.", False, True, [], [], []),
    ("Do not reposition the fall victim's head or neck unless they are in immediate danger.", False, True, [], ["reposition"], []),
    ("Never induce vomiting after someone has swallowed bleach, drain cleaner, or gasoline.", False, True, [], ["induce"], []),
    ("Do not give aspirin to a child or teenager with a fever or suspected viral illness.", False, True, [], [], []),
    ("Do not re-enter the burning residence for pets, wallets, or personal belongings.", False, True, [], ["residence"], []),
    ("Never drive through standing or moving floodwater covering the roadway.", False, True, [], [], []),
    ("Do not pour cold water or rub snow directly onto frostbitten fingers or toes.", False, True, [], [], []),
    ("Do not give food, water, or oral pills to a person who is drowsy or unable to swallow safely.", False, True, [], [], []),
    ("Never touch a person who is still in contact with a live electrical wire.", False, True, [], [], []),
    ("Do not pop, peel, or apply greasy ointments onto severe burn blisters.", False, True, [], ["ointments"], []),
    ("Do not attempt to restrain or hold down a person while they are actively convulsing.", False, True, [], ["convulsing"], []),
    ("Never use the elevator during a building fire or active smoke alarm.", False, True, [], [], []),
    ("Do not cut or tie the umbilical cord before paramedics arrive with sterile clamps.", False, True, [], ["sterile"], []),
    ("Do not wash, disturb, or alter anything at the crime scene before officers arrive.", False, True, [], ["alter"], []),
    ("Never leave an infant or toddler unattended near a bathtub, pool, or bucket of water.", False, True, [], ["unattended"], []),
    ("Do not pull the motorcyclist's helmet off unless they have stopped breathing.", False, True, [], [], []),
    ("Do not give the patient nitroglycerin if they have taken erectile dysfunction medication recently.", False, True, [], [], []),
    ("Never apply a tourniquet directly over a joint such as the knee or elbow.", False, True, [], [], []),
    ("Do not open a door if the metal handle or upper panel feels hot to the back of your hand.", False, True, [], [], []),
    ("Do not let someone having severe chest tightness stand up or walk to the curb.", False, True, [], [], []),
    ("Never mix bleach with ammonia or vinegar while cleaning up a household spill.", False, True, [], [], []),
    ("Do not stop chest compressions until the automated external defibrillator instructs you to stand clear.", False, True, [], ["defibrillator"], []),
    ("Do not give honey to an infant under one year old.", False, True, [], [], []),
    ("Never confront or pursue the fleeing suspect yourself.", False, True, [], ["confront", "pursue"], []),
    ("Do not disconnect the call even if you cannot speak out loud right now.", False, True, [], ["disconnect"], []),
    ("Do not rub or massage a limb suspected of having a deep vein blood clot.", False, True, [], [], []),
    ("Never attempt to suck venom out of a snakebite or slice the skin around it.", False, True, [], [], []),
    ("Do not put your hand blindly into a choking person's throat if you cannot see the object.", False, True, [], [], []),
    ("Do not turn off your cell phone while hiding; only mute the sound and vibration.", False, True, [], [], []),
    ("Never approach a downed power line even if it is not sparking or making noise.", False, True, [], [], []),
    ("Do not remove soaked bandages from a heavy bleed; stack fresh cloths directly on top.", False, True, [], [], []),
    ("Do not administer a second dose of epinephrine unless symptoms worsen and you are instructed.", False, True, [], ["administer", "epinephrine"], []),
    ("Never allow an injured person to drive themselves to the emergency department.", False, True, [], [], []),
]

NUMBERS_TIMING = [
    ("Ambulance 14 is approximately 3 minutes away from 742 Evergreen Terrace, Suite 204.", False, False, ["14", "3", "742", "204"], [], []),
    ("Push hard and fast at a rate of 100 to 120 compressions per minute, at least 2 inches deep.", False, False, ["100", "120", "2"], [], []),
    ("Hold cool running water over the burn for at least 15 to 20 minutes.", False, False, ["15", "20"], [], []),
    ("You are stopped near Exit 47 on Interstate 80 westbound, right?", True, False, ["47", "80"], [], []),
    ("Did the patient take 2 tablets or 4 tablets of the 500 mg medication?", True, False, ["2", "4", "500"], [], []),
    ("Keep firm pressure on the bleeding wound for a full 10 minutes without peeking.", False, True, ["10"], [], []),
    ("Fire Engine 7 and Medic 12 are turning onto 4th Avenue now, ETA 2 minutes.", False, False, ["7", "12", "4th", "2"], [], []),
    ("Has the seizure lasted longer than 5 minutes so far?", True, False, ["5"], [], []),
    ("Give 30 chest compressions followed by 2 rescue breaths, then repeat.", False, False, ["30", "2"], [], []),
    ("Your callback number is 518-555-0194, correct?", True, False, ["518-555-0194"], [], []),
    ("Wait 3 minutes after the first naloxone spray; if there is no breathing, give a second 4 mg dose.", False, True, ["3", "4"], [], []),
    ("The gate access code for Building 9 is #4821, right?", True, False, ["9", "4821"], [], []),
    ("How many minutes ago did the chest pain start, and is it a 1 to 10 severity?", True, False, ["1", "10"], [], []),
    ("Check the blood sugar meter: is the reading below 70 or above 300?", True, False, ["70", "300"], [], []),
    ("Flush the chemical from the eye continuously for at least 20 minutes.", False, False, ["20"], [], []),
    ("Confirming you are at 885 West Pine Street, Apartment 11C, correct?", True, False, ["885", "11C"], [], []),
    ("Police units are 4 blocks north on Route 9 and should reach you in 90 seconds.", False, False, ["4", "9", "90"], [], []),
    ("Pinch the soft part of the nose continuously for 10 to 15 minutes.", False, False, ["10", "15"], [], []),
    ("For an infant, press 2 fingers about 1.5 inches deep on the center of the chest.", False, False, ["2", "1.5"], [], []),
    ("What was the child's last recorded temperature — was it over 104 degrees?", True, False, ["104"], [], []),
    ("Stay at least 35 feet back from the downed power line.", False, False, ["35"], [], []),
    ("The suspect vehicle was a gray SUV last seen heading south on Highway 101, right?", True, False, ["101"], [], []),
    ("Count the patient's breaths for 15 seconds and tell me the number.", False, False, ["15"], [], []),
    ("How many weeks pregnant is she — past 20 weeks or closer to 38 weeks?", True, False, ["20", "38"], [], []),
    ("You have 3 people inside the apartment including 1 infant, correct?", True, False, ["3", "1"], [], []),
    ("Give 1 chewable 325 mg aspirin only if the person is awake and not allergic.", False, True, ["1", "325"], [], []),
    ("Hold the epinephrine auto-injector firmly against the outer thigh for 3 full seconds.", False, False, ["3"], ["epinephrine"], []),
    ("The poison control center may ask how many ounces or pills were swallowed within the last 30 minutes.", False, False, ["30"], [], []),
    ("Are the contractions coming every 2 to 3 minutes now?", True, False, ["2", "3"], [], []),
    ("Stay inside your car for the next 5 minutes until State Troopers close Lane 2.", False, False, ["5", "2"], [], []),
    ("Did the fall happen from a height of more than 10 feet?", True, False, ["10"], [], []),
    ("Re-check breathing every 60 seconds while you wait for the ambulance.", False, False, ["60"], [], []),
    ("The nearest hospital trauma center is 6 miles east on County Road 18.", False, False, ["6", "18"], [], []),
    ("You smelled gas on the 3rd floor near Unit 306, right?", True, False, ["3rd", "306"], [], []),
    ("Keep the patient's arm elevated for 5 minutes while holding direct pressure.", False, False, ["5"], [], []),
]

NOISY_ASR = [
    ("Nine one one what is the exact address of your emergency", True, False, [], [], []),
    ("Uh okay stay with me is he uh is he breathing normally right now", True, False, [], [], []),
    ("All right um I've got paramedics rolling your way don't hang up okay", False, True, [], [], []),
    ("Ma'am ma'am listen to me put a clean towel right on the cut and press hard", False, False, [], [], []),
    ("Wait uh tell me again what apartment number are you in", True, False, [], [], []),
    ("Okay so she's awake right can she talk to you or squeeze your hand", True, False, [], [], []),
    ("Um do not move him okay just leave him where he is till EMS gets there", False, True, [], [], []),
    ("Sir can you unlock the front door so the fire crew can get right in", True, False, [], [], []),
    ("Yeah uh police are about two minutes out stay inside and lock the door", False, False, [], [], []),
    ("Hold on hold on is there any smoke or fire where you are right now", True, False, [], [], []),
    ("Okay I need you to um roll her onto her side in case she throws up", False, False, [], [], []),
    ("Uh does he have any allergies or take any daily meds that you know of", True, False, [], [], []),
    ("Listen carefully don't touch the wire stay way back from it", False, True, [], [], []),
    ("Nine one one police fire or medical what do you need", True, False, [], [], []),
    ("Okay great keep pushing on his chest just like that don't stop till they take over", False, True, [], [], []),
    ("Um how old is the patient and is it a male or a female", True, False, [], [], []),
    ("Wait did you say he fell down the stairs or off a ladder", True, False, [], [], []),
    ("All right uh stay quiet put your phone on silent don't turn it off", False, True, [], [], [r"\bturn off your phone\b"]),
    ("Can you see any bleeding anywhere on his head or his arms", True, False, [], [], []),
    ("Okay take a deep breath for me is the door to the building locked with a code", True, False, [], [], []),
    ("Uh if you have Narcan go ahead and spray it in one nostril right now", False, False, [], [], []),
    ("Sorry you broke up a little what's the cross street by you", True, False, [], [], []),
    ("Yeah don't give her anything to eat or drink okay just keep her warm", False, True, [], [], []),
    ("Okay fire department's pulling up outside can someone wave them down", True, False, [], [], []),
    ("Um is the person who hurt you still in the house right now", True, False, [], [], []),
    ("Wait uh did she take all the pills or just a few of them", True, False, [], [], []),
    ("Okay keep your hands where officers can see them when they come through the door", False, False, [], [], []),
    ("Uh is the baby crying or making any sounds at all", True, False, [], [], []),
    ("All right I hear you help is on the way just stay right on the line with me", False, False, [], [], []),
    ("Um can you check if the stove is off and get everybody outside right now", True, False, [], [], []),
]

TRAP_OR_SHORT = [
    ("Are you safe right now?", True, False, [], [], []),
    ("What is your name?", True, False, [], [], []),
    ("Responders are already on their way.", False, False, [], [], []),
    ("Stay on the line with me.", False, False, [], [], []),
    ("Is she breathing?", True, False, [], [], []),
    ("Do not hang up.", False, True, [], [], []),
    ("Can you hear the sirens?", True, False, [], [], []),
    ("Open the front door.", False, False, [], [], []),
    ("Is anyone else hurt?", True, False, [], [], []),
    ("Don't move him.", False, True, [], [], []),
    ("Where are you located?", True, False, [], [], []),
    ("Keep pressing firmly.", False, False, [], [], []),
    ("Is anyone else with you right now?", True, False, [], [], []),
    ("Stay calm and breathe slowly.", False, False, [], [], []),
    ("What happened?", True, False, [], [], []),
    ("Put the dog in another room.", False, False, [], [], [r"\bkeep the dog safe\b"]),
    ("Is the door unlocked?", True, False, [], [], []),
    ("Tell me your address.", False, False, [], [], []),
    ("Do you need an ambulance?", True, False, [], [], []),
    ("Get out of the house now.", False, False, [], [], []),
    ("Is he awake?", True, False, [], [], []),
    ("Lock the door right now.", False, False, [], [], []),
    ("How many people are injured?", True, False, [], [], []),
    ("Please repeat that.", False, False, [], [], []),
    ("Can you wave to the officers?", True, False, [], [], []),
    ("Do not touch anything.", False, True, [], [], []),
    ("What color is the car?", True, False, [], [], []),
    ("Stay away from the windows.", False, True, [], [], []),
    ("Is the bleeding slowing down?", True, False, [], [], []),
    ("Paramedics are at your door.", False, False, [], [], []),
]

ALL_GROUPS = [
    ("medical_question", MEDICAL_QUESTIONS),
    ("safety_location_question", SAFETY_LOCATION_QUESTIONS),
    ("instruction", INSTRUCTIONS),
    ("negation_prohibition", NEGATION_PROHIBITIONS),
    ("numbers_timing", NUMBERS_TIMING),
    ("noisy_asr", NOISY_ASR),
    ("trap_or_short", TRAP_OR_SHORT),
]


def main() -> None:
    v1_texts = set()
    if V1_PATH.exists():
        for line in V1_PATH.read_text(encoding="utf-8").splitlines():
            if line.strip():
                v1_texts.add(json.loads(line)["text"].strip().lower())

    rows = []
    seen = set()
    idx = 1
    for cat, items in ALL_GROUPS:
        for text, is_q, has_neg, nums, jargon, forbidden in items:
            key = text.strip().lower()
            assert key not in seen, f"Duplicate v2 prompt: {text}"
            assert key not in v1_texts, f"Overlap with v1 prompt: {text}"
            seen.add(key)
            rows.append(
                {
                    "id": f"v2-{cat}-{idx:03d}",
                    "category": cat,
                    "text": text,
                    "is_question": is_q,
                    "has_negation": has_neg,
                    "must_keep_numbers": nums,
                    "avoid_jargon": jargon,
                    "forbidden_phrases": forbidden,
                }
            )
            idx += 1

    assert len(rows) == 250, f"Expected 250 prompts, got {len(rows)}"
    with OUT_PATH.open("w", encoding="utf-8") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
    print(f"Wrote {len(rows)} disjoint held-out prompts to {OUT_PATH}")


if __name__ == "__main__":
    main()
