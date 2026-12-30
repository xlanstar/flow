import { Trans, useLingui } from "@lingui/react/macro";
import { Link, useRouterState } from "@tanstack/react-router";
import { cn } from "cn";
import { ChevronRightIcon } from "lucide-react";
import { useState } from "react";

import { Collapsible, CollapsiblePanel, CollapsibleTrigger } from "@/components/ui/collapsible";
import type { NavPage, NavSection } from "@/lib/nav";
import { flattenPages, referenceSection } from "@/lib/sidebar";
import { docsUrl } from "@/lib/urls";

const itemClass =
    "block rounded-md px-2.5 py-1.5 text-muted-foreground text-sm transition-colors hover:bg-accent hover:text-foreground aria-[current=page]:bg-accent aria-[current=page]:font-medium aria-[current=page]:text-foreground";

function PageLink({ page, onNavigate, className }: { page: NavPage; onNavigate?: () => void; className?: string }) {
    return (
        <Link
            to="/docs/$"
            params={{ _splat: page.slug }}
            activeOptions={{ exact: true, includeSearch: false }}
            className={cn(itemClass, className)}
            onClick={onNavigate}
        >
            {page.name}
        </Link>
    );
}

function Item({ page, onNavigate }: { page: NavPage; onNavigate?: () => void }) {
    if (page.pages.length > 0) return <Group page={page} onNavigate={onNavigate} />;
    return (
        <li>
            <PageLink page={page} onNavigate={onNavigate} />
        </li>
    );
}

/** A page with nested pages: open while one of them is current, and toggled by the chevron. */
function Group({ page, onNavigate }: { page: NavPage; onNavigate?: () => void }) {
    const { t } = useLingui();
    const { name } = page;
    const pathname = useRouterState({ select: (state) => state.location.pathname });
    const current = flattenPages([page]).some((entry) => docsUrl(entry.slug) === pathname.replace(/\/+$/, ""));
    const [open, setOpen] = useState(current);
    // Client navigation keeps the sidebar mounted; reveal the current page when it moves into the group.
    const [wasCurrent, setWasCurrent] = useState(current);
    if (current !== wasCurrent) {
        setWasCurrent(current);
        if (current) setOpen(true);
    }
    return (
        <li>
            <Collapsible open={open} onOpenChange={setOpen}>
                <div className="flex items-center gap-0.5">
                    <PageLink page={page} onNavigate={onNavigate} className="flex-1" />
                    <CollapsibleTrigger
                        aria-label={t`Pages under ${name}`}
                        className="group text-muted-foreground hover:bg-accent hover:text-foreground flex size-7 shrink-0 items-center justify-center rounded-md transition-colors"
                    >
                        <ChevronRightIcon className="size-4 transition-transform group-data-panel-open:rotate-90 motion-reduce:transition-none" />
                    </CollapsibleTrigger>
                </div>
                <CollapsiblePanel className="motion-reduce:transition-none">
                    <ul className="ms-2.5 mt-0.5 flex flex-col gap-0.5 border-s ps-2">
                        {page.pages.map((child) => (
                            <Item key={child.slug} page={child} onNavigate={onNavigate} />
                        ))}
                    </ul>
                </CollapsiblePanel>
            </Collapsible>
        </li>
    );
}

function Section({ section, onNavigate }: { section: NavSection; onNavigate?: () => void }) {
    return (
        <div>
            <h2 className="text-muted-foreground px-2.5 pb-1.5 text-xs font-medium tracking-wider uppercase">
                {section.title}
            </h2>
            <ul className="flex flex-col gap-0.5">
                {section.pages.map((page) => (
                    <Item key={page.slug} page={page} onNavigate={onNavigate} />
                ))}
            </ul>
        </div>
    );
}

/** Sections from `sidebar.ts`; `Reference` sits at the bottom, below a divider. */
export function Sidebar({
    nav,
    onNavigate,
    className,
}: {
    nav: readonly NavSection[];
    onNavigate?: () => void;
    className?: string;
}) {
    const { t } = useLingui();
    const main = nav.filter((section) => section.title !== referenceSection);
    const reference = nav.find((section) => section.title === referenceSection);
    return (
        <nav aria-label={t`Docs`} className={cn("flex min-h-full flex-col gap-6", className)}>
            <ul>
                <li>
                    <Link
                        to="/docs/$"
                        params={{ _splat: "" }}
                        activeOptions={{ exact: true, includeSearch: false }}
                        className={itemClass}
                        onClick={onNavigate}
                    >
                        <Trans>Overview</Trans>
                    </Link>
                </li>
            </ul>
            {main.map((section) => (
                <Section key={section.title} section={section} onNavigate={onNavigate} />
            ))}
            {reference && (
                <div className="mt-auto border-t pt-6">
                    <Section section={reference} onNavigate={onNavigate} />
                </div>
            )}
        </nav>
    );
}
