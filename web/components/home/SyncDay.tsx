"use client";

import { useRef, useState, type PointerEvent, type ReactNode } from "react";
import { clockTime, dayMinutes, dayRecordCount, recordCountAt } from "@/lib/sampleDay";

// The day with a sync line across it. Left of the line the day is records in a database; right of
// it the day is still a chart on the iPhone. The line can be dragged, tapped, or moved with the
// arrow keys. The server renders it at its resting place, so it reads without JavaScript; CSS plays
// the opening sweep once.

const restMinute = 14 * 60 + 30;
const snapMinutes = 15;
const firstMinute = 0;

export function SyncDay({ chart, records }: { chart: ReactNode; records: ReactNode }) {
  const [minute, setMinute] = useState(restMinute);
  const [isTouched, setIsTouched] = useState(false);
  const stage = useRef<HTMLDivElement>(null);
  const sent = recordCountAt(minute);
  const part = minute / dayMinutes;

  function moveTo(next: number) {
    setIsTouched(true);
    setMinute(Math.min(dayMinutes, Math.max(firstMinute, next)));
  }

  function followPointer(event: PointerEvent<HTMLDivElement>) {
    const box = stage.current?.getBoundingClientRect();
    if (!box) return;
    const at = ((event.clientX - box.left) / box.width) * dayMinutes;
    moveTo(Math.round(at / snapMinutes) * snapMinutes);
  }

  return (
    <div
      ref={stage}
      className="day"
      data-touched={isTouched || undefined}
      onPointerDown={(event) => {
        if (event.button !== 0) return;
        event.currentTarget.setPointerCapture(event.pointerId);
        followPointer(event);
      }}
      onPointerMove={(event) => {
        if (event.currentTarget.hasPointerCapture(event.pointerId)) followPointer(event);
      }}
    >
      <div className="day-side day-phone" aria-hidden="true">
        {chart}
        <div className="day-room" style={{ left: `${part * 100}%` }}>
          <p className="day-count">
            <strong>{dayRecordCount - sent}</strong> still on your iPhone
          </p>
        </div>
      </div>
      <div
        className="day-side day-database"
        aria-hidden="true"
        style={{ clipPath: `inset(0 ${(1 - part) * 100}% 0 0)` }}
      >
        {records}
        <div className="day-room" style={{ right: `${(1 - part) * 100}%` }}>
          <p className="day-count"><strong>{sent}</strong> in your database</p>
        </div>
      </div>
      <SyncLine minute={minute} sent={sent} onMove={moveTo} />
    </div>
  );
}

function SyncLine({
  minute, sent, onMove
}: {
  minute: number;
  sent: number;
  onMove: (minute: number) => void;
}) {
  return (
    <div
      className="day-line"
      style={{ transform: `translateX(${(minute / dayMinutes) * 100}cqw)` }}
    >
      <input
        type="range"
        min={0}
        max={dayMinutes}
        step={snapMinutes}
        value={minute}
        onChange={(event) => onMove(Number(event.target.value))}
        aria-label="Time of the last sync, on a sample day"
        aria-valuetext={
          `${clockTime(minute)}: ${sent} records in your database, ` +
          `${dayRecordCount - sent} still on your iPhone`
        }
      />
      <span
        className="day-grip"
        aria-hidden="true"
        style={{ transform: `translateX(${(minute / dayMinutes) * -100}%)` }}
      >
        <svg viewBox="0 0 24 24">
          <path d="m9 7-5 5 5 5M15 7l5 5-5 5" />
        </svg>
        Synced {clockTime(minute)}
      </span>
    </div>
  );
}
