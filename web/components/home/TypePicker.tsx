"use client";

import { useState } from "react";
import { healthCategories, healthTypeCount } from "@/lib/healthTypes";

// All the types the app can sync, with the app's own category switches. Turning a category on
// darkens its names in place, so the visitor sees what would leave the iPhone and what would not.

const startCategories = ["Activity", "Heart", "Sleep & mindfulness"];

export function TypePicker() {
  const [picked, setPicked] = useState<ReadonlySet<string>>(() => new Set(startCategories));
  const pickedCount = healthCategories
    .filter(({ name }) => picked.has(name))
    .reduce((sum, { types }) => sum + types.length, 0);

  function toggle(name: string) {
    const next = new Set(picked);
    if (!next.delete(name)) next.add(name);
    setPicked(next);
  }

  return (
    <div className="types">
      <div className="types-switches" role="group" aria-label="Categories to sync">
        {healthCategories.map(({ name, types }) => (
          <button
            key={name}
            type="button"
            aria-pressed={picked.has(name)}
            onClick={() => toggle(name)}
          >
            {name} <span>{types.length}</span>
          </button>
        ))}
      </div>
      <p className="types-count" aria-live="polite">
        <strong>{pickedCount}</strong> of {healthTypeCount} types would sync
      </p>
      <ul className="types-wall">
        {healthCategories.flatMap(({ name, types }) =>
          types.map((type) => (
            <li key={type} data-on={picked.has(name) || undefined}>{type}</li>
          ))
        )}
      </ul>
    </div>
  );
}
