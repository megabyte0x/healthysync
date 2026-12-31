import {
  clockTime,
  dayMinutes,
  heartSamples,
  runSample,
  sleepSamples,
  stepsByHour
} from "@/lib/sampleDay";

// The same day drawn twice with the same geometry: `DayAsChart` is what Apple Health shows and
// `DayAsRecords` is what the database holds. The sync line uncovers one over the other, so a mark
// and its record must sit at the same place.

const heartMin = 44;
const heartMax = 160;
const stepsMax = Math.max(...stepsByHour);
const hourLabels = [3, 6, 9, 12, 15, 18, 21];

function across(minute: number): string {
  return `${((minute / dayMinutes) * 100).toFixed(3)}%`;
}

function heartHeight(bpm: number): number {
  return (1 - (bpm - heartMin) / (heartMax - heartMin)) * 100;
}

// Square-root scale: the evening run would otherwise flatten every other hour.
function stepHeight(steps: number): string {
  return `${(Math.sqrt(steps / stepsMax) * 100).toFixed(2)}%`;
}

function HourAxis() {
  return (
    <div className="day-axis">
      {hourLabels.map((hour) => (
        <span key={hour} style={{ left: across(hour * 60) }}>{clockTime(hour * 60)}</span>
      ))}
    </div>
  );
}

export function DayAsChart() {
  const points = heartSamples
    .map(({ minute, bpm }) => {
      const x = ((minute / dayMinutes) * 1000).toFixed(1);
      return `${x},${heartHeight(bpm).toFixed(1)}`;
    })
    .join(" ");

  return (
    <div className="day-lanes">
      <div className="day-lane day-heart">
        <svg viewBox="0 0 1000 100" preserveAspectRatio="none">
          <polyline points={points} vectorEffect="non-scaling-stroke" />
        </svg>
        <b className="day-name">Heart rate</b>
      </div>
      <div className="day-lane day-sleep">
        {sleepSamples.map(({ start, end, stage }) => (
          <i
            key={start}
            className={stage}
            style={{ left: across(start), width: across(end - start) }}
          />
        ))}
        <i
          className="run"
          style={{ left: across(runSample.start), width: across(runSample.end - runSample.start) }}
        />
        <b className="day-name">Sleep and workouts</b>
      </div>
      <div className="day-lane day-steps">
        {stepsByHour.map((steps, hour) => (
          <i
            key={hour}
            style={{ left: across(hour * 60), height: steps > 0 ? stepHeight(steps) : 0 }}
          />
        ))}
        <b className="day-name">Steps</b>
      </div>
      <HourAxis />
    </div>
  );
}

export function DayAsRecords() {
  return (
    <div className="day-lanes">
      <div className="day-lane day-heart">
        {heartSamples.filter((_, index) => index % 2 === 0).map(({ minute, bpm }) => (
          <span key={minute} style={{ left: across(minute), top: `${heartHeight(bpm)}%` }}>
            {bpm}
          </span>
        ))}
      </div>
      <div className="day-lane day-sleep">
        {sleepSamples.map(({ start, end, stage }) => (
          <i key={start} style={{ left: across(start), width: across(end - start) }}>
            <span>{stage.replace("asleep_", "")}</span>
          </i>
        ))}
        <i
          className="run"
          style={{ left: across(runSample.start), width: across(runSample.end - runSample.start) }}
        >
          <span>{runSample.type}</span>
        </i>
      </div>
      <div className="day-lane day-steps">
        {stepsByHour.map((steps, hour) => (
          <i
            key={hour}
            style={{ left: across(hour * 60), height: steps > 0 ? stepHeight(steps) : 0 }}
          >
            {steps > 0 && <span>{steps}</span>}
          </i>
        ))}
      </div>
      <HourAxis />
    </div>
  );
}
