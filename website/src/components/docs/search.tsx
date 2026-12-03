import { useNavigate } from "@tanstack/react-router";
import { cn } from "cn";
import { useStaticSearch } from "fumadocs-core/search/client";
import { FileTextIcon, HashIcon, SearchIcon, TextIcon } from "lucide-react";
import { useEffect, useMemo, useState } from "react";

import { Button } from "@/components/ui/button";
import {
    Command,
    CommandDialog,
    CommandDialogPopup,
    CommandEmpty,
    CommandFooter,
    CommandInput,
    CommandItem,
    CommandList,
    CommandPanel,
} from "@/components/ui/command";
import { Kbd, KbdGroup } from "@/components/ui/kbd";
import { searchIndexUrl } from "@/lib/urls";

interface Hit {
    id: string;
    url: string;
    type: "page" | "heading" | "text";
    content: string;
    /** Page › heading, for headings and paragraphs. */
    path: string[];
}

/** Search results are Markdown; the list shows plain text. */
function plain(markdown: string): string {
    return (
        markdown
            .replace(/!?\[([^\]]*)\]\([^)]*\)/g, "$1")
            .replace(/[`*_~]/g, "")
            // Table rows: drop the delimiter row, separate cells with a dot.
            .replace(/\|\s*:?-{3,}:?\s*(?=\|)/g, "")
            .replace(/(?:\s*\|\s*)+/g, " · ")
            .replace(/\s+/g, " ")
            .replace(/^ · | · $/g, "")
            .trim()
    );
}

const icons = { page: FileTextIcon, heading: HashIcon, text: TextIcon };

// Mounted only while the dialog is open: the index downloads on first use.
function SearchPanel({ onSelect }: { onSelect: (url: string) => void }) {
    const { search, onSearchChange, data, isLoading } = useStaticSearch({ from: searchIndexUrl });
    const hits = useMemo<Hit[]>(() => {
        const out: Hit[] = [];
        let page = "";
        let heading = "";
        for (const item of data?.items ?? []) {
            const rows = item.type === "table" ? item.rows : [item];
            for (const row of rows) {
                const content = plain(row.content);
                if (row.type === "page") {
                    page = content;
                    heading = "";
                } else if (row.type === "heading") {
                    heading = content;
                }
                const path =
                    row.type === "page" ? [] : row.type === "heading" ? [page] : [page, heading].filter(Boolean);
                out.push({ id: row.id, url: row.url, type: row.type, content, path });
            }
        }
        return out;
    }, [data]);

    return (
        <Command
            items={hits}
            filter={null}
            value={search}
            onValueChange={(value) => onSearchChange(value)}
            itemToStringValue={(hit) => (hit as Hit).content}
        >
            <CommandInput placeholder="搜尋文件…" aria-label="搜尋文件" />
            <CommandPanel className={cn(hits.length === 0 && !search && "hidden")}>
                <CommandEmpty>{isLoading ? "搜尋中…" : "沒有結果"}</CommandEmpty>
                <CommandList>
                    {(hit: Hit) => {
                        const Icon = icons[hit.type];
                        return (
                            <CommandItem
                                key={hit.id}
                                value={hit}
                                onClick={() => onSelect(hit.url)}
                                className="items-start gap-2.5"
                            >
                                <Icon className="text-muted-foreground mt-0.5 size-4 shrink-0" />
                                <span className="flex min-w-0 flex-col gap-0.5">
                                    {hit.path.length > 0 && (
                                        <span className="text-muted-foreground truncate text-xs">
                                            {hit.path.join(" › ")}
                                        </span>
                                    )}
                                    <span
                                        className={cn(
                                            hit.type === "text" ? "line-clamp-2 text-sm" : "font-medium text-sm",
                                        )}
                                    >
                                        {hit.content}
                                    </span>
                                </span>
                            </CommandItem>
                        );
                    }}
                </CommandList>
            </CommandPanel>
            <CommandFooter>
                <span className="flex items-center gap-2">
                    <KbdGroup>
                        <Kbd>↑</Kbd>
                        <Kbd>↓</Kbd>
                    </KbdGroup>
                    選擇
                    <Kbd>↵</Kbd>
                    開啟
                </span>
                <span className="flex items-center gap-2">
                    <Kbd>esc</Kbd>
                    關閉
                </span>
            </CommandFooter>
        </Command>
    );
}

export function Search() {
    const [open, setOpen] = useState(false);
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
        <CommandDialog open={open} onOpenChange={setOpen}>
            <Button
                variant="outline"
                size="sm"
                className="text-muted-foreground gap-2 max-md:size-8 max-md:px-0 md:w-48 md:justify-start"
                onClick={() => setOpen(true)}
                aria-label="搜尋文件（⌘K）"
            >
                <SearchIcon />
                <span className="max-md:sr-only">搜尋文件</span>
                <KbdGroup className="ms-auto max-md:hidden">
                    <Kbd>⌘</Kbd>
                    <Kbd>K</Kbd>
                </KbdGroup>
            </Button>
            <CommandDialogPopup aria-label="搜尋文件" className="motion-reduce:transition-opacity">
                {open && (
                    <SearchPanel
                        onSelect={(url) => {
                            setOpen(false);
                            void navigate({ href: url });
                        }}
                    />
                )}
            </CommandDialogPopup>
        </CommandDialog>
    );
}
