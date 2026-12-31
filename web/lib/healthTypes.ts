import { assert } from "./assert";

// Every Apple Health type the app can sync, under the app's own categories and names. The source is
// `HealthDataType` in `HealthSync/Services/HealthNormalizer.swift`; change the two together.

// The examples are the few types most people know. The home page shows them in place of the list.
export type HealthCategory = {
  name: string;
  examples: readonly string[];
  types: readonly string[];
};

export const healthCategories: readonly HealthCategory[] = [
  {
    name: "Activity",
    examples: ["Steps", "Workouts", "Flights climbed"],
    types: [
      "Active energy", "Apple exercise time", "Apple move time", "Apple stand time", "Basal energy",
      "Cross country skiing speed", "Cycling cadence", "Cycling functional threshold power",
      "Cycling power", "Cycling speed", "Distance cross country skiing", "Distance cycling",
      "Distance downhill snow sports", "Distance paddle sports", "Distance rowing",
      "Distance skating sports", "Distance swimming", "Walking and running distance",
      "Distance wheelchair", "Estimated workout effort score", "Flights climbed", "Nike fuel",
      "Paddle sports speed", "Physical effort", "Push count", "Rowing speed", "Running power",
      "Running speed", "Steps", "Swimming stroke count", "Underwater depth", "Workout effort score",
      "Workouts"
    ]
  },
  {
    name: "Heart",
    examples: ["Heart rate", "HRV", "VO2 max"],
    types: [
      "Atrial fibrillation burden", "Heart rate", "Heart rate recovery one minute",
      "Resting heart rate", "HRV", "Peripheral perfusion index", "VO2 max",
      "Walking heart rate average", "Blood pressure diastolic", "Blood pressure systolic",
      "High heart rate event", "Irregular heart rhythm event", "Low cardio fitness event",
      "Low heart rate event", "Rapid pounding or fluttering heartbeat", "Skipped heartbeat"
    ]
  },
  {
    name: "Sleep & mindfulness",
    examples: ["Sleep", "Mindful session"],
    types: [
      "Mindful session", "Sleep", "Night sweats", "Sleep changes"
    ]
  },
  {
    name: "Body",
    examples: ["Weight", "Height", "Body temperature"],
    types: [
      "Apple sleeping wrist temperature", "Body fat percentage", "Weight", "Body mass index",
      "Electrodermal activity", "Height", "Lean body mass", "Waist circumference",
      "Basal body temperature", "Body temperature"
    ]
  },
  {
    name: "Respiratory",
    examples: ["Oxygen saturation", "Respiratory rate"],
    types: [
      "Apple sleeping breathing disturbances", "Forced expiratory volume 1",
      "Forced vital capacity", "Inhaler usage", "Oxygen saturation", "Peak expiratory flow rate",
      "Respiratory rate", "Sleep apnea event", "Chest tightness or pain", "Coughing",
      "Shortness of breath", "Wheezing"
    ]
  },
  {
    name: "Nutrition",
    examples: ["Water", "Dietary protein", "Dietary caffeine"],
    types: [
      "Dietary biotin", "Dietary caffeine", "Dietary calcium", "Dietary energy",
      "Dietary carbohydrates", "Dietary chloride", "Dietary cholesterol", "Dietary chromium",
      "Dietary copper", "Dietary fat monounsaturated", "Dietary fat polyunsaturated",
      "Dietary fat saturated", "Dietary fat", "Dietary fiber", "Dietary folate", "Dietary iodine",
      "Dietary iron", "Dietary magnesium", "Dietary manganese", "Dietary molybdenum",
      "Dietary niacin", "Dietary pantothenic acid", "Dietary phosphorus", "Dietary potassium",
      "Dietary protein", "Dietary riboflavin", "Dietary selenium", "Dietary sodium",
      "Dietary sugar", "Dietary thiamin", "Dietary vitamin A", "Dietary vitamin B12",
      "Dietary vitamin B6", "Dietary vitamin C", "Dietary vitamin D", "Dietary vitamin E",
      "Dietary vitamin K", "Water", "Dietary zinc"
    ]
  },
  {
    name: "Mobility",
    examples: ["Walking speed", "Stair ascent speed"],
    types: [
      "Apple walking steadiness", "Running ground contact time", "Running stride length",
      "Running vertical oscillation", "Six minute walk test distance", "Stair ascent speed",
      "Stair descent speed", "Walking asymmetry percentage", "Walking double support percentage",
      "Walking speed", "Walking step length", "Number of times fallen",
      "Apple walking steadiness event"
    ]
  },
  {
    name: "Hearing & environment",
    examples: ["Headphone audio exposure", "Time in daylight"],
    types: [
      "Environmental audio exposure", "Environmental sound reduction", "Headphone audio exposure",
      "Time in daylight", "UV exposure", "Water temperature", "Environmental audio exposure event",
      "Headphone audio exposure event"
    ]
  },
  {
    name: "Clinical",
    examples: ["Blood glucose", "Insulin delivery"],
    types: [
      "Blood alcohol content", "Insulin delivery", "Number of alcoholic beverages", "Blood glucose"
    ]
  },
  {
    name: "Reproductive health",
    examples: ["Menstrual flow", "Pregnancy"],
    types: [
      "Bleeding after pregnancy", "Bleeding during pregnancy", "Cervical mucus quality",
      "Contraceptive", "Infrequent menstrual cycles", "Intermenstrual bleeding",
      "Irregular menstrual cycles", "Lactation", "Menstrual flow", "Ovulation test result",
      "Persistent intermenstrual bleeding", "Pregnancy", "Pregnancy test result",
      "Progesterone test result", "Prolonged menstrual periods", "Sexual activity",
      "Vaginal dryness"
    ]
  },
  {
    name: "Symptoms & events",
    examples: ["Headache", "Fever", "Fatigue"],
    types: [
      "Apple stand hour", "Handwashing event", "Toothbrushing event", "Abdominal cramps", "Acne",
      "Appetite changes", "Bladder incontinence", "Bloating", "Breast pain", "Chills",
      "Constipation", "Diarrhea", "Dizziness", "Dry skin", "Fainting", "Fatigue", "Fever",
      "Generalized body ache", "Hair loss", "Headache", "Heartburn", "Hot flashes", "Loss of smell",
      "Loss of taste", "Lower back pain", "Memory lapse", "Mood changes", "Nausea", "Pelvic pain",
      "Runny nose", "Sinus congestion", "Sore throat", "Vomiting"
    ]
  }
];

export const healthTypeCount = healthCategories.reduce((sum, { types }) => sum + types.length, 0);

const names = healthCategories.flatMap(({ types }) => types);
assert(new Set(names).size === names.length, "every health type is listed once");
assert(
  healthCategories.every(({ examples, types }) => examples.every((name) => types.includes(name))),
  "every example is one of its category's types"
);
assert(healthTypeCount === 189, "the app syncs 189 types; update the website's copy with the list");
