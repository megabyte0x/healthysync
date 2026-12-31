"use client";

import { useEffect, useRef, useState } from "react";
import { assert } from "@/lib/assert";

// One batch followed from Apple Health to the database. The drawing stays in view while the five
// beats scroll past, and the whole section takes the color of the batch's state: amber while it
// waits, coral when an upload fails, mint once it is saved. The app uses the same three colors.

const beats = [
  {
    title: "Apple Health saves something new.",
    body:
      "Apple Health wakes HealthSync when the types you picked change. An hourly or daily " +
      "check catches the rest. iOS decides the exact moment.",
    log: "New records in Apple Health"
  },
  {
    title: "The batch waits in a queue.",
    body:
      "New records are written to a queue on your iPhone first, so none of this depends on a " +
      "good connection.",
    log: "3 records queued"
  },
  {
    title: "The upload fails, and nothing is lost.",
    body:
      "No signal, or your server is down. The batch stays in the queue and goes out again with " +
      "the next sync.",
    log: "Upload failed, still queued"
  },
  {
    title: "Your server says it has it.",
    body:
      "Only then does the batch count as sent. A record keeps the same ID on every try, so the " +
      "included server skips the ones it already has.",
    log: "200 · received 3, duplicates 0"
  },
  {
    title: "Delete it in Health, and it goes here too.",
    body:
      "HealthSync sends deletions as well. Your copy keeps matching what Apple Health says, " +
      "without a cleanup job.",
    log: "200 · deleted 1"
  }
];

const batch = [
  { type: "step_count", value: "1243" },
  { type: "heart_rate", value: "88" },
  { type: "running", value: "46 min" }
];

export function BatchTrip() {
  const [beat, setBeat] = useState(0);
  const list = useRef<HTMLOListElement>(null);

  useEffect(() => {
    if (!list.current) return;
    const items = [...list.current.children];
    // The beat that crosses this height is current. On narrow screens the drawing takes the top of
    // the screen, so the text is read lower down.
    const line = matchMedia("(max-width: 900px)").matches ? 74 : 56;
    const observer = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) {
          if (entry.isIntersecting) setBeat(items.indexOf(entry.target));
        }
      },
      { rootMargin: `-${line}% 0px -${100 - line}% 0px` }
    );
    for (const item of items) observer.observe(item);
    return () => observer.disconnect();
  }, []);

  return (
    <section className="trip" id="features" data-beat={beat} aria-labelledby="trip-title">
      <div className="hp-shell trip-grid">
        <h2 id="trip-title">Follow one batch from your iPhone to your database.</h2>
        <TripDrawing beat={beat} />
        <ol className="trip-beats" ref={list}>
          {beats.map(({ title, body }) => (
            <li key={title}>
              <h3>{title}</h3>
              <p>{body}</p>
            </li>
          ))}
        </ol>
      </div>
    </section>
  );
}

function TripDrawing({ beat }: { beat: number }) {
  assert(beat >= 0 && beat < beats.length, "the drawing shows one of the beats");

  return (
    <div className="trip-drawing" aria-hidden="true">
      <div className="trip-place trip-phone">
        <p>On your iPhone</p>
        <BatchRows />
      </div>
      <div className="trip-place trip-database">
        <p>In your database</p>
      </div>
      <div className="trip-batch"><BatchRows /></div>
      <p className="trip-log" key={beat}>{beats[beat].log}</p>
    </div>
  );
}

function BatchRows() {
  return (
    <ul>
      {batch.map(({ type, value }) => (
        <li key={type}><span>{type}</span><b>{value}</b></li>
      ))}
    </ul>
  );
}

assert(new Set(beats.map(({ title }) => title)).size === beats.length, "beat titles repeat");
assert(new Set(batch.map(({ type }) => type)).size === batch.length, "batch types repeat");
