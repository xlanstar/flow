import { Trans, useLingui } from "@lingui/react/macro";
import { type ComponentType, type ReactNode, useMemo } from "react";

import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import type { ChartTable } from "@/lib/chart/data";
import type { ChartData, ChartSpec, ChartType, SpecOf } from "@/lib/chart/spec";

import { BarChart } from "./bar";

/** One renderer per chart type of `lib/chart/spec.ts`. */
const renderers: { [T in ChartType]: ComponentType<{ spec: SpecOf<T>; table: ChartTable }> } = {
    bar: BarChart,
};

/** A table drawn as a chart (`remark-chart.ts`); `children` is the table, one tab away. */
export function Chart({ data, children }: { data: string; children: ReactNode }) {
    const { t } = useLingui();
    const { spec, table } = useMemo(() => JSON.parse(data) as ChartData, [data]);
    const Renderer = renderers[spec.type] as ComponentType<{ spec: ChartSpec; table: ChartTable }>;
    return (
        <figure data-slot="chart" className="bg-card rounded-xl border p-4">
            <Tabs defaultValue="chart" className="gap-4">
                {/* The default /72 tint is below 4.5:1 for inactive labels. */}
                <TabsList size="sm" aria-label={t`View`} className="text-muted-foreground self-end">
                    <TabsTab value="chart">
                        <Trans>Chart</Trans>
                    </TabsTab>
                    <TabsTab value="table">
                        <Trans>Table</Trans>
                    </TabsTab>
                </TabsList>
                <TabsPanel value="chart">
                    <Renderer spec={spec} table={table} />
                </TabsPanel>
                {/* Kept in the HTML for search engines and readers without JavaScript. */}
                <TabsPanel value="table" keepMounted className="[&_[data-slot=table-container]]:my-0 [&_table]:my-0">
                    {children}
                </TabsPanel>
            </Tabs>
        </figure>
    );
}
