import { guides } from "@/lib/docs";

export function DocsShell({
  activeSlug,
  children
}: {
  activeSlug?: string;
  children: React.ReactNode;
}) {
  const activeTitle = guides.find((guide) => guide.slug === activeSlug)?.title;

  return (
    <div className="docs-shell">
      <aside className="docs-sidebar">
        <div className="docs-sidebar-desktop">
          <p className="docs-nav-label">Documentation</p>
          <GuideLinks activeSlug={activeSlug} />
        </div>
        <details className="docs-sidebar-mobile">
          <summary>
            <span className="docs-nav-label">Browse docs</span>
            <span>{activeTitle ?? "Overview"}</span>
          </summary>
          <GuideLinks activeSlug={activeSlug} />
        </details>
      </aside>
      <main className="docs-content" id="docs-content" tabIndex={-1}>{children}</main>
    </div>
  );
}

function GuideLinks({ activeSlug }: { activeSlug?: string }) {
  return (
    <nav aria-label="Documentation">
      <a href="/docs" aria-current={activeSlug === undefined ? "page" : undefined}>Overview</a>
      {guides.map((guide) => (
        <a
          key={guide.slug}
          href={`/docs/${guide.slug}`}
          aria-current={guide.slug === activeSlug ? "page" : undefined}
        >
          {guide.title}
        </a>
      ))}
      <a className="docs-agent-link" href="/llms.txt">Documentation for agents</a>
    </nav>
  );
}
