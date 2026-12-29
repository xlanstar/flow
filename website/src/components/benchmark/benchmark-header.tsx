import { Plural, Trans, useLingui } from "@lingui/react/macro";
import { Link } from "@tanstack/react-router";
import { cn } from "cn";
import { BookOpenIcon, type LucideIcon, ScaleIcon } from "lucide-react";

import { Label } from "@/components/ui/label";
import { Select, SelectItem, SelectPopup, SelectTrigger, SelectValue } from "@/components/ui/select";
import type { MachineSummary } from "@/lib/benchmark/summary";
import { dateFormats } from "@/lib/date";
import { repoUrl } from "@/lib/site";
import { textLinkClass } from "@/lib/utils";

/** Title, links to the docs, environment and machine select. */
export function BenchmarkHeader({
    machines,
    machine,
    onMachineChange,
}: {
    machines: MachineSummary[];
    machine: MachineSummary | undefined;
    onMachineChange: (baseline: string | undefined) => void;
}) {
    return (
        <header className="flex flex-wrap items-end justify-between gap-6">
            <div className="flex flex-col gap-3">
                <h1 className="text-3xl font-semibold tracking-tight sm:text-4xl">Benchmark</h1>
                <div className="flex flex-wrap gap-x-4 gap-y-1">
                    <DocLink slug="benchmark" icon={BookOpenIcon}>
                        <Trans>Method and metrics</Trans>
                    </DocLink>
                    <DocLink slug="compete" icon={ScaleIcon}>
                        <Trans>Comparison with other players</Trans>
                    </DocLink>
                </div>
                {machine && <MachineEnvironment machine={machine} />}
            </div>
            {machine && (
                <div className="flex flex-col gap-1.5">
                    <Label id="machine-label">
                        <Trans>Machine</Trans>
                    </Label>
                    <Select
                        items={machines.map((m) => ({ value: m.baseline, label: `${m.baseline} (${m.chip})` }))}
                        value={machine.baseline}
                        onValueChange={(value) => onMachineChange(value ?? undefined)}
                    >
                        <SelectTrigger className="min-w-56" aria-labelledby="machine-label">
                            <SelectValue />
                        </SelectTrigger>
                        <SelectPopup>
                            {machines.map((m) => (
                                <SelectItem key={m.baseline} value={m.baseline}>
                                    {m.baseline} ({m.chip})
                                </SelectItem>
                            ))}
                        </SelectPopup>
                    </Select>
                </div>
            )}
        </header>
    );
}

function DocLink({ slug, icon: Icon, children }: { slug: string; icon: LucideIcon; children: React.ReactNode }) {
    return (
        <Link
            to="/docs/$"
            params={{ _splat: slug }}
            className={cn(textLinkClass, "text-foreground inline-flex items-center gap-1 font-medium")}
        >
            <Icon aria-hidden="true" className="size-3.5" />
            {children}
        </Link>
    );
}

/** One line; the chip is already in the machine select. */
function MachineEnvironment({ machine }: { machine: MachineSummary }) {
    const { t, i18n } = useLingui();
    const date = dateFormats(i18n.locale).shortDateTime.format(new Date(machine.date));
    const items: [key: string, React.ReactNode][] = [
        ["model", machine.model],
        ["macOS", `macOS ${machine.macOS}`],
        ["xcode", machine.xcode],
        ["swift", machine.swift],
        ["runs", <Plural key="runs" value={machine.runs} one="# record" other="# records" />],
        [
            "latest",
            <>
                <Trans>Latest {date}</Trans>{" "}
                <a
                    className={cn(textLinkClass, "text-foreground font-mono")}
                    href={`${repoUrl}/commit/${machine.commit}`}
                    target="_blank"
                    rel="noopener noreferrer"
                >
                    {machine.commit.slice(0, 7)}
                </a>
                {machine.dirty && " (dirty)"}
            </>,
        ],
    ];
    return (
        <ul
            aria-label={t`Environment`}
            className="text-muted-foreground flex flex-wrap gap-x-2 gap-y-1 text-sm [&>li:not(:last-child)]:after:ms-2 [&>li:not(:last-child)]:after:content-['·']"
        >
            {items.map(([key, item]) => (
                <li key={key}>{item}</li>
            ))}
        </ul>
    );
}
