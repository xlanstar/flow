import { useEffect, useRef, useState } from "react";

type State = "waiting" | "entered";

/**
 * Plays the `reveal:` animations inside the element once it scrolls into view. Spread the result on the element.
 *
 * Without JS, already on screen, or above it when hydrated, the attribute stays off and the prerendered final state
 * shows: nothing visible ever disappears. The variants are in styles/app.css.
 */
export function useReveal<T extends Element>() {
    const ref = useRef<T>(null);
    const [state, setState] = useState<State>();
    useEffect(() => {
        const element = ref.current;
        if (!element || element.getBoundingClientRect().top < innerHeight) return;
        setState("waiting");
        // Clear of the bottom edge, so the start is seen.
        const observer = new IntersectionObserver(
            ([entry]) => {
                if (!entry?.isIntersecting) return;
                setState("entered");
                observer.disconnect();
            },
            { rootMargin: "0px 0px -15% 0px" },
        );
        observer.observe(element);
        return () => observer.disconnect();
    }, []);
    return { ref, "data-reveal": state };
}
