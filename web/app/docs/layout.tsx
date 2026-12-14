import { SiteFooter, SiteHeader } from "@/components/SiteChrome";

export default function DocsLayout({ children }: { children: React.ReactNode }) {
  return (
    <div className="docs-page">
      <a className="docs-skip" href="#docs-content">Skip to documentation</a>
      <SiteHeader />
      {children}
      <SiteFooter />
    </div>
  );
}
