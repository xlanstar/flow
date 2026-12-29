import { useLingui } from "@lingui/react/macro";
import { Link } from "@tanstack/react-router";
import { MenuIcon } from "lucide-react";
import { useState } from "react";

import { Search } from "@/components/docs/search";
import { Sidebar } from "@/components/docs/sidebar";
import { Button } from "@/components/ui/button";
import { buttonVariants } from "@/components/ui/button-variants";
import { Sheet, SheetHeader, SheetPanel, SheetPopup, SheetTitle, SheetTrigger } from "@/components/ui/sheet";
import type { NavSection } from "@/lib/nav";
import { repoUrl } from "@/lib/site";

import { GitHubIcon } from "./github-icon";
import { LanguageLinks } from "./language-links";
import { Logo } from "./logo";
import { siteLinks } from "./site-links";
import { ThemeToggle } from "./theme";

const navLinkClass =
    "rounded-md px-2.5 py-1.5 text-muted-foreground text-sm transition-colors hover:text-foreground data-[status=active]:text-foreground";

function MobileMenu({ nav }: { nav: readonly NavSection[] }) {
    const { t, i18n } = useLingui();
    const [open, setOpen] = useState(false);
    const close = () => setOpen(false);
    return (
        <Sheet open={open} onOpenChange={setOpen}>
            <SheetTrigger render={<Button variant="ghost" size="icon" className="lg:hidden" aria-label={t`Menu`} />}>
                <MenuIcon />
            </SheetTrigger>
            <SheetPopup
                side="left"
                className="motion-reduce:transition-opacity"
                closeProps={{ "aria-label": t`Close menu` }}
            >
                <SheetHeader>
                    <SheetTitle>
                        <Link to="/" onClick={close}>
                            <Logo />
                        </Link>
                    </SheetTitle>
                </SheetHeader>
                <SheetPanel className="flex min-h-full flex-col gap-6">
                    <ul className="flex flex-col gap-0.5 border-b pb-6">
                        {siteLinks.map(({ label, ...link }) => (
                            <li key={label.id}>
                                <Link
                                    {...link}
                                    className="hover:bg-accent block rounded-md px-2.5 py-1.5 text-sm"
                                    onClick={close}
                                >
                                    {i18n._(label)}
                                </Link>
                            </li>
                        ))}
                    </ul>
                    <Sidebar nav={nav} onNavigate={close} className="flex-1" />
                </SheetPanel>
            </SheetPopup>
        </Sheet>
    );
}

export function Header({ nav }: { nav: readonly NavSection[] }) {
    const { t, i18n } = useLingui();
    return (
        <header className="bg-background/80 sticky top-0 z-40 border-b backdrop-blur-lg">
            <div className="mx-auto flex h-14 max-w-screen-2xl items-center gap-2 px-4 sm:px-6">
                <MobileMenu nav={nav} />
                <Link to="/" className="me-4 rounded-md" aria-label={t`Flow home`}>
                    <Logo />
                </Link>
                <nav aria-label={t`Main`} className="flex items-center gap-1 max-lg:hidden">
                    {siteLinks.map(({ label, ...link }) => (
                        <Link key={label.id} {...link} className={navLinkClass}>
                            {i18n._(label)}
                        </Link>
                    ))}
                </nav>
                <div className="ms-auto flex items-center gap-1.5">
                    <Search />
                    <LanguageLinks />
                    <ThemeToggle />
                    <a
                        href={repoUrl}
                        target="_blank"
                        rel="noopener noreferrer"
                        aria-label="GitHub"
                        className={buttonVariants({ variant: "ghost", size: "icon" })}
                    >
                        <GitHubIcon className="size-4" />
                    </a>
                </div>
            </div>
        </header>
    );
}
