import { type ComponentProps, type RefObject, useEffect, useRef, useState } from "react";

/** Whether `ref` scrolls horizontally; rechecks when it resizes or its content changes. */
export function useOverflowX(ref: RefObject<HTMLElement | null>): boolean {
    const [overflow, setOverflow] = useState(false);
    useEffect(() => {
        const element = ref.current;
        if (!element) return;
        const update = () => setOverflow(element.scrollWidth > element.clientWidth);
        const resize = new ResizeObserver(update);
        resize.observe(element);
        for (const child of element.children) resize.observe(child);
        // Content rendered later, such as a mermaid SVG.
        const mutation = new MutationObserver(update);
        mutation.observe(element, { childList: true, subtree: true });
        update();
        return () => {
            resize.disconnect();
            mutation.disconnect();
        };
    }, [ref]);
    return overflow;
}

/** A horizontal scroller in the tab order only while it overflows, so keyboards can scroll it. */
export function ScrollRegion(props: ComponentProps<"div">) {
    const ref = useRef<HTMLDivElement>(null);
    const overflow = useOverflowX(ref);
    // oxlint-disable-next-line jsx-a11y/no-noninteractive-tabindex -- WCAG 2.1.1: overflowing content must be scrollable by keyboard
    return <div {...props} ref={ref} tabIndex={overflow ? 0 : undefined} />;
}
