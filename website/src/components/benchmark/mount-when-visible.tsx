import { type ReactNode, useEffect, useRef, useState } from "react";

/** Renders `children` once the placeholder nears the viewport; Playback has hundreds of charts. */
export function MountWhenVisible({ height, children }: { height: number; children: ReactNode }) {
    const ref = useRef<HTMLDivElement>(null);
    const [visible, setVisible] = useState(false);

    useEffect(() => {
        const element = ref.current;
        if (!element || visible) return;
        const observer = new IntersectionObserver(
            (entries) => {
                if (entries.some((entry) => entry.isIntersecting)) setVisible(true);
            },
            { rootMargin: "400px 0px" },
        );
        observer.observe(element);
        return () => observer.disconnect();
    }, [visible]);

    return (
        // The tint marks the chart area while scrolling fast, so the card does not look empty.
        <div ref={ref} style={{ minHeight: height }} className={visible ? undefined : "bg-muted rounded-lg"}>
            {visible ? children : null}
        </div>
    );
}
