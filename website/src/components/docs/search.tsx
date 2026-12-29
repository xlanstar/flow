import { Dialog } from "@base-ui/react/dialog";
import { Trans, useLingui } from "@lingui/react/macro";
import { useNavigate } from "@tanstack/react-router";
import { SearchIcon } from "lucide-react";
import { lazy, Suspense, useEffect, useState } from "react";

import { Button } from "@/components/ui/button";
import { Kbd, KbdGroup } from "@/components/ui/kbd";

// The popup, combobox and search engine stay out of the entry chunk (not even command.tsx, or the bundler keeps
// it there); hovering the button starts the download.
const loadPopup = () => import("./search-popup");
const SearchPopup = lazy(loadPopup);

export function Search() {
    const { t } = useLingui();
    const [open, setOpen] = useState(false);
    // Stays mounted after the first open, so closing still animates.
    const [used, setUsed] = useState(false);
    if (open && !used) setUsed(true);
    const navigate = useNavigate();

    useEffect(() => {
        const onKeyDown = (event: KeyboardEvent) => {
            if (event.key === "k" && (event.metaKey || event.ctrlKey)) {
                event.preventDefault();
                setOpen((value) => !value);
            }
        };
        document.addEventListener("keydown", onKeyDown);
        return () => document.removeEventListener("keydown", onKeyDown);
    }, []);

    return (
        <Dialog.Root open={open} onOpenChange={setOpen}>
            <Button
                variant="outline"
                size="sm"
                className="text-muted-foreground gap-2 max-md:size-8 max-md:px-0 md:w-48 md:justify-start"
                onClick={() => setOpen(true)}
                onPointerEnter={() => void loadPopup()}
                onFocus={() => void loadPopup()}
                aria-label={t`Search docs (⌘K)`}
            >
                <SearchIcon />
                <span className="max-md:sr-only">
                    <Trans>Search docs</Trans>
                </span>
                <KbdGroup className="ms-auto max-md:hidden">
                    <Kbd>⌘</Kbd>
                    <Kbd>K</Kbd>
                </KbdGroup>
            </Button>
            {used && (
                <Suspense>
                    <SearchPopup
                        open={open}
                        onSelect={(url) => {
                            setOpen(false);
                            void navigate({ href: url });
                        }}
                    />
                </Suspense>
            )}
        </Dialog.Root>
    );
}
