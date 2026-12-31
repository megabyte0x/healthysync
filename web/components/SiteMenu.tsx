"use client";

import { useRef } from "react";

// The navigation on narrow screens. A native disclosure opens it, so it works before the page's
// JavaScript has loaded; the script only closes it again after a link to the same page.
export function SiteMenu({ links }: { links: { href: string; label: string }[] }) {
  const menu = useRef<HTMLDetailsElement>(null);

  function close() {
    if (menu.current) menu.current.open = false;
  }

  return (
    <details
      className="hs-menu"
      ref={menu}
      onKeyDown={(event) => {
        if (event.key !== "Escape") return;
        close();
        menu.current?.querySelector("summary")?.focus();
      }}
    >
      <summary aria-label="Menu">
        <svg aria-hidden="true" viewBox="0 0 24 24">
          <path d="M4 8h16" />
          <path d="M4 16h16" />
        </svg>
      </summary>
      <nav aria-label="Menu">
        {links.map(({ href, label }) => (
          <a key={href} href={href} onClick={close}>{label}</a>
        ))}
      </nav>
    </details>
  );
}
