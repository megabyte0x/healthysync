import { assert } from "./assert";

// One made-up day of Apple Health data. The home page draws it twice, as a chart and as records,
// and the code samples quote it, so that one number can be followed from the top of the page to
// the API's answer. Everything is fixed: the page is the same on every build.

export const dayMinutes = 24 * 60;

export type HeartSample = { minute: number; bpm: number };
export type SleepStage = "asleep_core" | "asleep_deep" | "asleep_rem" | "awake";
export type SleepSample = { start: number; end: number; stage: SleepStage };

const heartStepMinutes = 15;

// Beats per minute at the start of each hour. The last value closes the day.
const heartByHour = [
  58, 54, 52, 50, 51, 55, 61, 84, 92, 74, 71, 76, 82, 79, 72, 70, 75, 88, 96, 151, 104, 82, 70, 63,
  58
];

// A fixed wobble keeps the line from looking drawn with a ruler.
const heartWobble = [0, 3, -2, 5, -4, 2, 6, -3, 1, -5, 4, -1];

export const heartSamples: readonly HeartSample[] = Array.from(
  { length: dayMinutes / heartStepMinutes },
  (_, index) => {
    const minute = index * heartStepMinutes;
    const hour = Math.floor(minute / 60);
    const part = (minute % 60) / 60;
    const eased = part * part * (3 - 2 * part);
    const base = heartByHour[hour] + (heartByHour[hour + 1] - heartByHour[hour]) * eased;
    return { minute, bpm: Math.round(base + heartWobble[index % heartWobble.length]) };
  }
);

// Steps in each hour. Hours without steps have no record, as in Apple Health.
export const stepsByHour: readonly number[] = [
  0, 0, 0, 0, 0, 0, 86, 412, 1243, 318, 154, 96, 874, 602, 121, 208, 143, 967, 731, 5210, 684, 247,
  58, 0
];

export const sleepSamples: readonly SleepSample[] = [
  { start: 12, end: 58, stage: "asleep_core" },
  { start: 58, end: 110, stage: "asleep_deep" },
  { start: 110, end: 171, stage: "asleep_core" },
  { start: 171, end: 194, stage: "asleep_rem" },
  { start: 194, end: 238, stage: "asleep_deep" },
  { start: 238, end: 304, stage: "asleep_core" },
  { start: 304, end: 312, stage: "awake" },
  { start: 312, end: 351, stage: "asleep_rem" },
  { start: 351, end: 402, stage: "asleep_core" }
];

export const runSample = { start: 18 * 60 + 52, end: 19 * 60 + 38, type: "running" } as const;

// Every record's end, so that counting the ones before the sync line is one filter. A record can
// only sync once it has ended.
const recordEnds: readonly number[] = [
  ...heartSamples.map(({ minute }) => minute + 1),
  ...stepsByHour.flatMap((steps, hour) => (steps > 0 ? [(hour + 1) * 60] : [])),
  ...sleepSamples.map(({ end }) => end),
  runSample.end
];

export const dayRecordCount = recordEnds.length;

/** Counts the day's records that a sync at this minute would have sent. */
export function recordCountAt(minute: number): number {
  assert(minute >= 0, "a sync cannot run before the day starts");
  assert(minute <= dayMinutes, "a sync cannot run after the day ends");
  return recordEnds.filter((end) => end <= minute).length;
}

/** Formats a minute of the day as a 24-hour clock time, such as "08:30". */
export function clockTime(minute: number): string {
  assert(Number.isInteger(minute), "a clock time has whole minutes");
  const hours = Math.floor(minute / 60);
  return `${String(hours).padStart(2, "0")}:${String(minute % 60).padStart(2, "0")}`;
}

export const threadHour = 8;
export const threadSteps = stepsByHour[threadHour];

const walkedHours = stepsByHour.filter((steps) => steps > 0);
export const stepSummary = {
  count: walkedHours.length,
  total: walkedHours.reduce((sum, steps) => sum + steps, 0),
  minimum: Math.min(...walkedHours),
  maximum: Math.max(...walkedHours)
};

assert(stepsByHour.length === 24, "the sample day has one step count for each hour");
assert(heartByHour.length === 25, "the heart rate needs a value at both ends of every hour");
assert(threadSteps === 1243, "the code samples quote this step count");
assert(recordCountAt(dayMinutes) === dayRecordCount, "every record ends within the day");
