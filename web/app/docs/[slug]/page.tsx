import type { Metadata } from "next";
import { notFound } from "next/navigation";
import { assert, AssertionError } from "@/lib/assert";
import { findGuide, guides, type DocBlock, type Guide } from "@/lib/docs";
import { absoluteUrl, ORGANIZATION_ID } from "@/lib/site";
import { DocsShell } from "../DocsShell";

type Props = { params: Promise<{ slug: string }> };

export function generateStaticParams() {
  const params = guides.map(({ slug }) => ({ slug }));
  assert(params.length === guides.length, "every guide must get a static page");
  return params;
}

export async function generateMetadata({ params }: Props): Promise<Metadata> {
  const { slug } = await params;
  // The slug comes from the URL, so an unknown one is a 404, not an assertion.
  const guide = findGuide(slug);
  if (!guide) {
    notFound();
  }
  assert(guide.slug === slug, "the metadata must describe the requested guide");

  return {
    title: guide.title,
    description: guide.description,
    alternates: {
      canonical: `/docs/${slug}`,
      types: { "text/markdown": `/docs/${slug}/index.md` }
    },
    openGraph: { title: guide.title, description: guide.description, url: `/docs/${slug}` }
  };
}

export default async function GuidePage({ params }: Props) {
  const { slug } = await params;
  // The slug comes from the URL, so an unknown one is a 404, not an assertion.
  const guide = findGuide(slug);
  if (!guide) {
    notFound();
  }
  const guideIndex = guides.indexOf(guide);
  assert(guideIndex >= 0, "a found guide must be one of the published guides");
  const nextGuide = guides[guideIndex + 1];

  return (
    <DocsShell activeSlug={slug}>
      <article className="docs-article">
        <script
          type="application/ld+json"
          dangerouslySetInnerHTML={{ __html: guideStructuredDataJson(guide) }}
        />
        <header className="docs-intro">
          <a className="docs-up" href="/docs">All documentation</a>
          <h1>{guide.title}</h1>
          <p className="docs-lede">{guide.description}</p>
          <a className="docs-markdown" href={`/docs/${slug}/index.md`}>Read as Markdown</a>
        </header>
        <nav className="docs-toc" aria-label="On this page">
          <p className="docs-nav-label">On this page</p>
          <ul>
            {guide.sections.map((section) => (
              <li key={section.id}><a href={`#${section.id}`}>{section.title}</a></li>
            ))}
          </ul>
        </nav>
        <div className="docs-reading">
          {guide.sections.map((section) => (
            <section className="docs-section" key={section.id} aria-labelledby={section.id}>
              <h2 id={section.id}>{section.title}</h2>
              {section.blocks.map((block, index) => <Block key={index} block={block} />)}
            </section>
          ))}
          <footer className="docs-footer">
            <a href="/docs">← All documentation</a>
            <GuideFooterNext nextGuide={nextGuide} />
          </footer>
        </div>
      </article>
    </DocsShell>
  );
}

function GuideFooterNext({ nextGuide }: { nextGuide: Guide | undefined }) {
  if (nextGuide) {
    return <a href={`/docs/${nextGuide.slug}`}>{nextGuide.title} →</a>;
  } else {
    return <a href="/support">Get support →</a>;
  }
}

function Block({ block }: { block: DocBlock }) {
  switch (block.kind) {
    case "paragraph": {
      return <p>{block.text}</p>;
    }
    case "list": {
      assert(block.items.length > 0, "a list block must have at least one item");
      return <ul>{block.items.map((item) => <li key={item}>{item}</li>)}</ul>;
    }
    case "steps": {
      return (
        <ol className="docs-steps">
          {block.items.map((item) => <li key={item}>{item}</li>)}
        </ol>
      );
    }
    case "callout": {
      return (
        <div className={`docs-callout docs-callout-${block.tone}`}>
          <p><strong>{block.title}</strong></p>
          <p>{block.text}</p>
        </div>
      );
    }
    case "table": {
      return (
        <div className="docs-table-wrap">
          <table className="docs-table">
            <thead><tr>{block.headers.map((header) => (
              <th key={header} scope="col">{header}</th>
            ))}</tr></thead>
            <tbody>
              {block.rows.map(([label, description]) => (
                <tr key={label}><th scope="row">{label}</th><td>{description}</td></tr>
              ))}
            </tbody>
          </table>
        </div>
      );
    }
    case "code": {
      return (
        <figure className="docs-code">
          <figcaption>{block.language}</figcaption>
          <pre tabIndex={0} aria-label={`${block.language} example`}>
            <code>{block.text}</code>
          </pre>
        </figure>
      );
    }
    case "link": {
      return <p><a href={block.href}>{block.label} →</a></p>;
    }
    default: {
      const unknown: never = block;
      throw new AssertionError(`unknown doc block: ${JSON.stringify(unknown)}`);
    }
  }
}

// The JSON is embedded in a script element, so `<` is escaped to keep a title such as
// "</script>" from closing the element early.
function guideStructuredDataJson(guide: Guide) {
  const json = JSON.stringify({
    "@context": "https://schema.org",
    "@type": "TechArticle",
    "@id": absoluteUrl(`/docs/${guide.slug}#article`),
    url: absoluteUrl(`/docs/${guide.slug}`),
    headline: guide.title,
    description: guide.description,
    inLanguage: "en",
    publisher: { "@id": ORGANIZATION_ID },
    mainEntityOfPage: absoluteUrl(`/docs/${guide.slug}`)
  }).replace(/</g, "\\u003c");
  assert(!json.includes("<"), "embedded structured data must not contain a raw '<'");
  return json;
}
