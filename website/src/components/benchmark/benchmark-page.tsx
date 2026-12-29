import { Trans } from "@lingui/react/macro";
import { ChartLineIcon } from "lucide-react";

import { Empty, EmptyDescription, EmptyHeader, EmptyMedia, EmptyTitle } from "@/components/ui/empty";
import { type MachineSummary, pickMachine } from "@/lib/benchmark/summary";

import { BenchmarkHeader } from "./benchmark-header";
import { HighlightCards } from "./highlight-cards";
import { TrendSection } from "./trend-section";
import { useBenchmarkSearch } from "./use-benchmark-search";

/** `/benchmark`: header, highlights and trends of the selected machine. */
export function BenchmarkPage({ machines }: { machines: MachineSummary[] }) {
    const [search, update] = useBenchmarkSearch();
    const machine = pickMachine(machines, search.baseline);
    return (
        <main className="mx-auto w-full max-w-screen-2xl px-4 py-10 sm:px-6">
            <BenchmarkHeader
                machines={machines}
                machine={machine}
                onMachineChange={(baseline) => update({ baseline })}
            />
            {machine ? (
                <div className="mt-8 flex flex-col gap-6">
                    <HighlightCards machine={machine} />
                    <TrendSection machine={machine} />
                </div>
            ) : (
                <Empty className="mt-16">
                    <EmptyHeader>
                        <EmptyMedia variant="icon">
                            <ChartLineIcon />
                        </EmptyMedia>
                        <EmptyTitle>
                            <Trans>No records yet</Trans>
                        </EmptyTitle>
                        <EmptyDescription>
                            <Trans>
                                Results in Benchmarks/History/, recorded by scripts/bench.sh baseline, appear here.
                            </Trans>
                        </EmptyDescription>
                    </EmptyHeader>
                </Empty>
            )}
        </main>
    );
}
