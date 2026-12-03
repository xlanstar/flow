import { Settings2Icon } from "lucide-react";
import { useEffect, useRef } from "react";

import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Menu, MenuCheckboxItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import type { Target } from "@/lib/benchmark/schema";

import { useBenchmarkSearch } from "./use-benchmark-search";

/** Target tabs, text filter and display options; sticky above the series. */
export function TrendFilterBar({ available, target }: { available: readonly Target[]; target: Target }) {
    const [search, update] = useBenchmarkSearch();
    const filterBar = useRef<HTMLDivElement>(null);

    // The bar wraps to a varying height; app.css adds it to the scroll padding so focus stays clear of it.
    useEffect(() => {
        const bar = filterBar.current;
        if (!bar) return;
        const root = document.documentElement;
        const observer = new ResizeObserver(() =>
            root.style.setProperty("--filter-bar-height", `${bar.offsetHeight}px`),
        );
        observer.observe(bar);
        return () => {
            observer.disconnect();
            root.style.removeProperty("--filter-bar-height");
        };
    }, []);

    // Sticky from md only: wrapped onto several rows, it would cover much of a phone screen.
    return (
        <div
            ref={filterBar}
            className="bg-background/85 -mx-4 flex flex-wrap items-center gap-x-6 gap-y-3 border-b px-4 py-3 backdrop-blur-lg sm:-mx-6 sm:px-6 md:sticky md:top-14 md:z-30"
        >
            <Tabs value={target} onValueChange={(value) => update({ target: value as Target })}>
                {/* The default /72 tint is below 4.5:1 for inactive labels. */}
                <TabsList aria-label="Target" className="text-muted-foreground">
                    {available.map((t) => (
                        <TabsTab key={t} value={t}>
                            {t}
                        </TabsTab>
                    ))}
                </TabsList>
            </Tabs>
            <div className="flex items-center gap-2 md:ms-auto">
                <Input
                    type="search"
                    aria-label="篩選 test 或 metric"
                    placeholder="篩選 test 或 metric"
                    className="w-56"
                    size="sm"
                    value={search.q}
                    onChange={(event) => update({ q: event.currentTarget.value })}
                />
                <Menu>
                    <MenuTrigger render={<Button variant="outline" size="sm" />}>
                        <Settings2Icon aria-hidden="true" />
                        顯示
                    </MenuTrigger>
                    <MenuPopup align="end">
                        <MenuCheckboxItem
                            variant="switch"
                            checked={search.constant}
                            onCheckedChange={(checked) => update({ constant: checked })}
                        >
                            不變的序列
                        </MenuCheckboxItem>
                        <MenuCheckboxItem
                            variant="switch"
                            checked={search.dirty}
                            onCheckedChange={(checked) => update({ dirty: checked })}
                        >
                            dirty 紀錄
                        </MenuCheckboxItem>
                    </MenuPopup>
                </Menu>
            </div>
        </div>
    );
}
