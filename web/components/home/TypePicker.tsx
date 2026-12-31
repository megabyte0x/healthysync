"use client";

import { useState } from "react";
import { healthCategories, healthTypeCount } from "@/lib/healthTypes";

// All the types the app can sync, one row for each of the app's own categories. Switching a row on
// fills it, so the visitor sees what would leave the iPhone and what would not. A row names a few
// familiar types and opens to the whole list, which is always in the page for search engines.

const startCategories = ["Activity", "Heart", "Sleep & mindfulness"];
const foodPrefix = "Dietary ";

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
      <p className="types-count" aria-live="polite">
        <strong>{pickedCount}</strong> of {healthTypeCount} would sync
      </p>
      <ul className="types-rows">
        {healthCategories.map(({ name, examples, types }) => (
          <li key={name} data-on={picked.has(name) || undefined}>
            <button
              type="button"
              role="switch"
              aria-checked={picked.has(name)}
              onClick={() => toggle(name)}
            >
              <span className="types-switch" aria-hidden="true" />
              <strong>{name}</strong>
            </button>
            <details>
              <summary aria-label={`All ${types.length} types in ${name}`}>
                <span className="types-examples">{examples.map(shortName).join(", ")}</span>
                <span className="types-size"><span>All </span>{types.length}</span>
              </summary>
              <ul>
                {types.map((type) => <li key={type}>{shortName(type)}</li>)}
              </ul>
            </details>
          </li>
        ))}
      </ul>
    </div>
  );
}

// The app calls most of its nutrition types "Dietary iron" and so on. Under the heading Nutrition
// the first word only repeats.
function shortName(type: string): string {
  if (!type.startsWith(foodPrefix)) return type;
  const rest = type.slice(foodPrefix.length);
  return rest[0].toUpperCase() + rest.slice(1);
}
