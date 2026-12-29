import type { MessageDescriptor } from "@lingui/core";
import { msg } from "@lingui/core/macro";
import { useLingui } from "@lingui/react/macro";
import { MonitorIcon, MoonIcon, SunIcon } from "lucide-react";
import { useEffect, useSyncExternalStore } from "react";

import { Button } from "@/components/ui/button";

export type Theme = "system" | "light" | "dark";

const storageKey = "theme";
const darkQuery = "(prefers-color-scheme: dark)";

/** Runs in `<head>` before the first paint, so the page never flashes the other theme. */
export const themeScript = `(()=>{try{const t=localStorage.getItem("${storageKey}");document.documentElement.classList.toggle("dark",t==="dark"||(t!=="light"&&matchMedia("${darkQuery}").matches))}catch{}})()`;

function readTheme(): Theme {
    try {
        const value = localStorage.getItem(storageKey);
        return value === "light" || value === "dark" ? value : "system";
    } catch {
        return "system";
    }
}

function applyTheme(theme: Theme) {
    const dark = theme === "dark" || (theme === "system" && matchMedia(darkQuery).matches);
    document.documentElement.classList.toggle("dark", dark);
}

const listeners = new Set<() => void>();

function subscribeTheme(listener: () => void) {
    listeners.add(listener);
    // Another tab changed the theme.
    const onStorage = (event: StorageEvent) => {
        if (event.key !== storageKey) return;
        applyTheme(readTheme());
        listener();
    };
    window.addEventListener("storage", onStorage);
    return () => {
        listeners.delete(listener);
        window.removeEventListener("storage", onStorage);
    };
}

function setTheme(theme: Theme) {
    try {
        if (theme === "system") localStorage.removeItem(storageKey);
        else localStorage.setItem(storageKey, theme);
    } catch {
        // Private mode: the choice lasts for this page only.
    }
    applyTheme(theme);
    for (const listener of listeners) listener();
}

/** Whether the page is dark, following the `dark` class of `<html>`. */
export function useIsDark(): boolean {
    return useSyncExternalStore(
        (listener) => {
            const observer = new MutationObserver(listener);
            observer.observe(document.documentElement, { attributes: true, attributeFilter: ["class"] });
            return () => observer.disconnect();
        },
        () => document.documentElement.classList.contains("dark"),
        () => false,
    );
}

const next: Record<Theme, Theme> = { system: "light", light: "dark", dark: "system" };
const labels: Record<Theme, MessageDescriptor> = { system: msg`System`, light: msg`Light`, dark: msg`Dark` };
const icons = { system: MonitorIcon, light: SunIcon, dark: MoonIcon };

export function ThemeToggle() {
    // The server does not know the stored theme and renders "system".
    const theme = useSyncExternalStore(subscribeTheme, readTheme, () => "system" as const);

    useEffect(() => {
        if (theme !== "system") return;
        const media = matchMedia(darkQuery);
        const onChange = () => applyTheme("system");
        media.addEventListener("change", onChange);
        return () => media.removeEventListener("change", onChange);
    }, [theme]);

    const { t, i18n } = useLingui();
    const current = i18n._(labels[theme]);
    const following = i18n._(labels[next[theme]]);
    const Icon = icons[theme];
    return (
        <Button
            variant="ghost"
            size="icon"
            aria-label={t`Theme: ${current}. Switch to ${following}`}
            title={t`Theme: ${current}`}
            onClick={() => setTheme(next[theme])}
        >
            <Icon />
        </Button>
    );
}
