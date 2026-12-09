import { type RefObject, useEffect, useId, useRef, useState } from "react";

import { useIsDark } from "@/components/site/theme";

import { useOverflowX } from "./scroll-region";

/** Whether `ref` has come within a screen of the viewport; stays true after. */
function useNearViewport(ref: RefObject<HTMLElement | null>): boolean {
    const [near, setNear] = useState(false);
    useEffect(() => {
        const element = ref.current;
        if (!element || near) return;
        const observer = new IntersectionObserver(
            (entries) => {
                if (entries.some((entry) => entry.isIntersecting)) setNear(true);
            },
            { rootMargin: "100% 0px" },
        );
        observer.observe(element);
        return () => observer.disconnect();
    }, [ref, near]);
    return near;
}

/** Rendered in the browser; mermaid loads only once a diagram nears the viewport. */
export function Mermaid({ chart }: { chart: string }) {
    const id = useId().replace(/[^a-zA-Z0-9_-]/g, "");
    const dark = useIsDark();
    const [rendered, setRendered] = useState<{ svg: string; dark: boolean }>();
    const ref = useRef<HTMLElement>(null);
    const overflow = useOverflowX(ref);
    const near = useNearViewport(ref);

    useEffect(() => {
        if (!near) return;
        // Hydration renders with the server snapshot (light) first; skip it on dark pages instead of drawing twice.
        if (dark !== document.documentElement.classList.contains("dark")) return;
        const renderId = `mermaid-${id}-${dark ? "d" : "l"}`;
        let cancelled = false;
        void import("mermaid")
            .then(async ({ default: mermaid }) => {
                mermaid.initialize({
                    startOnLoad: false,
                    theme: dark ? "dark" : "neutral",
                    fontFamily: "inherit",
                    securityLevel: "strict",
                    // Mermaid 12 defaults to elk, which is stubbed out (vite.config.ts).
                    layout: "dagre",
                    // The dark default (#585858) leaves edge labels below 4.5:1.
                    themeVariables: dark ? { edgeLabelBackground: "#262626" } : {},
                });
                const { svg } = await mermaid.render(renderId, chart);
                if (!cancelled) setRendered({ svg, dark });
            })
            // The source below stays readable when a diagram fails.
            .catch((error: unknown) => {
                // A failed render leaves its scratch container in <body>.
                document.getElementById(`d${renderId}`)?.remove();
                console.warn("Mermaid render failed", error);
            });
        return () => {
            cancelled = true;
        };
    }, [chart, dark, id, near]);

    return (
        <figure
            ref={ref}
            data-slot="mermaid"
            // oxlint-disable-next-line jsx-a11y/no-noninteractive-tabindex -- WCAG 2.1.1: overflowing diagrams must be scrollable by keyboard
            tabIndex={overflow ? 0 : undefined}
            className="bg-card my-6 overflow-x-auto rounded-xl border p-4"
        >
            {rendered ? (
                // Phones scroll a 40rem diagram rather than shrink its labels; mermaid's inline max-width still caps it.
                <div
                    className="[&_svg]:mx-auto [&_svg]:block [&_svg]:h-auto max-md:[&_svg]:w-160"
                    // oxlint-disable-next-line react/no-danger -- mermaid output with securityLevel strict
                    dangerouslySetInnerHTML={{ __html: rendered.svg }}
                />
            ) : (
                <pre className="text-muted-foreground my-0 font-mono text-xs">{chart}</pre>
            )}
        </figure>
    );
}
