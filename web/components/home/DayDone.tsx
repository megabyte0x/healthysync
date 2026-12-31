"use client";

import { useEffect, useRef, type ReactNode } from "react";

// The day from the top of the page, now fully synced. The line finishes its way across once the
// strip scrolls into view. Without JavaScript the strip is simply complete.
export function DayDone({ chart, records }: { chart: ReactNode; records: ReactNode }) {
  const strip = useRef<HTMLDivElement>(null);

  useEffect(() => {
    const element = strip.current;
    if (!element) return;
    const isAbove = element.getBoundingClientRect().top < window.innerHeight;
    if (isAbove || matchMedia("(prefers-reduced-motion: reduce)").matches) return;
    element.dataset.sweep = "waiting";
    const observer = new IntersectionObserver(
      ([entry]) => {
        if (!entry.isIntersecting) return;
        element.dataset.sweep = "done";
        observer.disconnect();
      },
      { threshold: 0.6 }
    );
    observer.observe(element);
    return () => observer.disconnect();
  }, []);

  return (
    <div className="day day-done" ref={strip} aria-hidden="true">
      <div className="day-side day-phone">{chart}</div>
      <div className="day-side day-database">{records}</div>
      <div className="day-line" />
    </div>
  );
}
