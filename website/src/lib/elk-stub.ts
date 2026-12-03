// Replaces elkjs (EPL-2.0 OR GPL-3.0-or-later); the site accepts permissive licenses only. Mermaid 12 defaults to `layout: elk`, so
// components/mdx/mermaid.tsx sets `dagre`; the e2e tests fail if a diagram reaches this.
export default function ELK(): never {
    throw new Error("Mermaid's elk layout is not available on this site.");
}
