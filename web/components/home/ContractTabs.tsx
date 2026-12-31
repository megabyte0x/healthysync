"use client";

import { useRef, useState, type KeyboardEvent, type ReactNode } from "react";
import { assert } from "@/lib/assert";

export type ContractTab = { id: string; label: string; note: string; code: ReactNode };

// Tabs over the API's request and answers. All panels are in the page, so they can be read and
// found without JavaScript running first; only the chosen one is shown.
export function ContractTabs({ tabs }: { tabs: ContractTab[] }) {
  assert(tabs.length > 1, "tabs need something to switch between");
  const [current, setCurrent] = useState(tabs[0].id);
  const list = useRef<HTMLDivElement>(null);

  function moveWithKeys(event: KeyboardEvent<HTMLDivElement>) {
    const at = tabs.findIndex(({ id }) => id === current);
    const last = tabs.length - 1;
    const targets: Record<string, number | undefined> = {
      ArrowRight: at === last ? 0 : at + 1,
      ArrowLeft: at === 0 ? last : at - 1,
      Home: 0,
      End: last
    };
    const next = targets[event.key];
    if (next === undefined) return;
    event.preventDefault();
    setCurrent(tabs[next].id);
    list.current?.querySelectorAll("button")[next].focus();
  }

  return (
    <div className="contract">
      <div
        className="contract-tabs"
        role="tablist"
        aria-label="API examples"
        ref={list}
        onKeyDown={moveWithKeys}
      >
        {tabs.map(({ id, label }) => (
          <button
            key={id}
            type="button"
            role="tab"
            id={`contract-tab-${id}`}
            aria-controls={`contract-${id}`}
            aria-selected={id === current}
            tabIndex={id === current ? 0 : -1}
            onClick={() => setCurrent(id)}
          >
            {label}
          </button>
        ))}
      </div>
      {tabs.map(({ id, note, code }) => (
        <div
          key={id}
          role="tabpanel"
          id={`contract-${id}`}
          aria-labelledby={`contract-tab-${id}`}
          hidden={id !== current}
        >
          <p>{note}</p>
          <pre tabIndex={0}>{code}</pre>
        </div>
      ))}
    </div>
  );
}
