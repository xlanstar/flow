import { useLingui } from "@lingui/react/macro";
import { cn } from "cn";
import { AnchorProvider, ScrollProvider, TOCItem, type TOCItemType } from "fumadocs-core/toc";
import { ChevronDownIcon } from "lucide-react";
import { type ReactNode, useRef } from "react";

import { Collapsible, CollapsiblePanel, CollapsibleTrigger } from "@/components/ui/collapsible";

const indent: Record<number, string> = { 2: "ps-3", 3: "ps-6", 4: "ps-9" };

function Items({ toc, scroll }: { toc: TOCItemType[]; scroll?: boolean }) {
    return (
        <ul className="flex flex-col border-s text-sm">
            {toc.map((item) => (
                <li key={item.url}>
                    <TOCItem
                        href={item.url}
                        autoScroll={scroll}
                        className={cn(
                            "-ms-px block border-s border-transparent py-1 pe-2 text-muted-foreground transition-colors hover:text-foreground data-[active=true]:border-signal data-[active=true]:text-foreground",
                            indent[item.depth] ?? "ps-3",
                        )}
                    >
                        {item.title}
                    </TOCItem>
                </li>
            ))}
        </ul>
    );
}

export function TocProvider({ toc, children }: { toc: TOCItemType[]; children: ReactNode }) {
    return (
        <AnchorProvider toc={toc} single>
            {children}
        </AnchorProvider>
    );
}

/** Desktop: beside the content, follows scrolling. */
export function Toc({ toc, title, className }: { toc: TOCItemType[]; title?: string; className?: string }) {
    const { t } = useLingui();
    const ref = useRef<HTMLElement>(null);
    if (toc.length === 0) return null;
    return (
        <nav ref={ref} aria-labelledby="toc-title" className={cn("max-h-full overflow-y-auto", className)}>
            <p id="toc-title" className="mb-3 text-sm font-medium">
                {title ?? t`On this page`}
            </p>
            <ScrollProvider containerRef={ref}>
                <Items toc={toc} scroll />
            </ScrollProvider>
        </nav>
    );
}

/** Mobile: collapsed at the top of the content. */
export function TocCollapsible({ toc, title }: { toc: TOCItemType[]; title?: string }) {
    const { t } = useLingui();
    const name = title ?? t`On this page`;
    if (toc.length === 0) return null;
    return (
        <Collapsible className="bg-card rounded-xl border xl:hidden">
            <CollapsibleTrigger className="group flex w-full items-center justify-between px-4 py-2.5 text-sm font-medium">
                {name}
                <ChevronDownIcon className="text-muted-foreground size-4 transition-transform group-data-panel-open:rotate-180" />
            </CollapsibleTrigger>
            <CollapsiblePanel className="motion-reduce:transition-none">
                <nav aria-label={name} className="max-h-80 overflow-y-auto px-4 pb-3">
                    <Items toc={toc} />
                </nav>
            </CollapsiblePanel>
        </Collapsible>
    );
}
