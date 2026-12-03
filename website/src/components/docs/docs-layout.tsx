import type { ReactNode } from "react";

import { ScrollArea } from "@/components/ui/scroll-area";
import type { NavSection } from "@/lib/nav";

import { Sidebar } from "./sidebar";

/** Sidebar, content, and an optional aside (TOC) from `xl`. */
export function DocsLayout({
    nav,
    aside,
    children,
}: {
    nav: readonly NavSection[];
    aside?: ReactNode;
    children: ReactNode;
}) {
    return (
        <div className="mx-auto flex w-full max-w-screen-2xl flex-1">
            {/* Not `aside`: the `nav` inside is the landmark. */}
            <div className="sticky top-14 h-[calc(100svh-3.5rem)] w-64 shrink-0 border-e max-lg:hidden">
                {/* Content stretches to the viewport so `Reference` stays at the bottom. */}
                <ScrollArea
                    scrollFade
                    className="**:data-[slot=scroll-area-content]:flex **:data-[slot=scroll-area-content]:min-h-full **:data-[slot=scroll-area-content]:flex-col"
                >
                    <Sidebar nav={nav} className="flex-1 px-3 py-8" />
                </ScrollArea>
            </div>
            <main className="min-w-0 flex-1 px-4 py-10 sm:px-8 lg:px-12">{children}</main>
            {aside && (
                <div className="sticky top-14 h-[calc(100svh-3.5rem)] w-60 shrink-0 py-10 pe-6 max-xl:hidden">
                    {aside}
                </div>
            )}
        </div>
    );
}
