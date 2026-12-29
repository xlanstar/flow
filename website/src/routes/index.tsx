import type { MessageDescriptor } from "@lingui/core";
import { msg } from "@lingui/core/macro";
import { Trans, useLingui } from "@lingui/react/macro";
import { createFileRoute, Link } from "@tanstack/react-router";
import { createServerFn } from "@tanstack/react-start";
import { staticFunctionMiddleware } from "@tanstack/start-static-server-functions";
import { cn } from "cn";
import { ArrowRightIcon, DownloadIcon } from "lucide-react";
import type { ReactNode } from "react";

import { CopyButton } from "@/components/copy-button";
import { CompeteChart } from "@/components/home/compete-chart";
import { Marker, Pipeline } from "@/components/home/pipeline";
import { Progress } from "@/components/home/progress";
import { SignalPath } from "@/components/home/signal-path";
import { Button } from "@/components/ui/button";
import { buttonVariants } from "@/components/ui/button-variants";
import type { CompeteHero } from "@/lib/benchmark/compete-hero";
import type { EngineDefaults } from "@/lib/engine";
import { formatList } from "@/lib/format-list";
import type { RequirementGroup } from "@/lib/requirements";
import { pageHead } from "@/lib/seo";
import { brewCommand, downloadUrl, released, taglines, version } from "@/lib/site";

const getProgress = createServerFn({ method: "GET" })
    .middleware([staticFunctionMiddleware])
    .handler(async (): Promise<RequirementGroup[]> => {
        const [{ readFile }, path, { repoRoot }, { parseRequirements }] = await Promise.all([
            import("node:fs/promises"),
            import("node:path"),
            import("@/lib/project"),
            import("@/lib/requirements"),
        ]);
        return parseRequirements(await readFile(path.join(repoRoot, "docs", "requirements.md"), "utf8"));
    });

const getCompeteHero = createServerFn({ method: "GET" })
    .middleware([staticFunctionMiddleware])
    .handler(async (): Promise<CompeteHero | null> => {
        const [{ loadCompete }, { competeHero }] = await Promise.all([
            import("@/lib/benchmark/load"),
            import("@/lib/benchmark/compete-hero"),
        ]);
        return competeHero(loadCompete()) ?? null;
    });

/** The pipeline simulation runs with the engine's queue limits. */
const getEngine = createServerFn({ method: "GET" })
    .middleware([staticFunctionMiddleware])
    .handler(async (): Promise<EngineDefaults> => {
        const [{ readFile }, path, { repoRoot }, { engineSources, parseEngineDefaults }] = await Promise.all([
            import("node:fs/promises"),
            import("node:path"),
            import("@/lib/project"),
            import("@/lib/engine"),
        ]);
        const read = (file: string) => readFile(path.join(repoRoot, file), "utf8");
        return parseEngineDefaults(await read(engineSources.configuration), await read(engineSources.submitter));
    });

export const Route = createFileRoute("/")({
    loader: async () => {
        const [progress, compete, engine] = await Promise.all([getProgress(), getCompeteHero(), getEngine()]);
        return { progress, compete, engine };
    },
    head: ({ match: { context } }) => {
        const tagline = taglines[context.locale];
        return pageHead({
            locale: context.locale,
            description: context.i18n._(
                msg`${tagline}: zero-copy, Metal 4, and an extensible image processing pipeline.`,
            ),
            path: "/",
        });
    },
    component: Home,
});

/** The first three are numbered on the data flow diagram. */
const principles: {
    title: MessageDescriptor;
    body: MessageDescriptor;
    link?: { to: "/benchmark"; label: MessageDescriptor };
}[] = [
    {
        title: msg`Zero-copy`,
        body: msg`From decoder output to display, frames stay in IOSurface, CVPixelBuffer, and MTLTexture. The CPU moves no pixels.`,
    },
    {
        title: msg`Metal 4`,
        body: msg`Low-overhead submission with MTL4CommandQueue and argument tables, after hardware decoding in VideoToolbox. Software decoders take what the hardware cannot.`,
    },
    {
        title: msg`Frame Graph`,
        body: msg`Image processing is a Frame Graph and a Display Graph. The built-in steps fuse into a single pass; modules and shaders add nodes you can reorder.`,
    },
    {
        title: msg`Commands and Properties`,
        body: msg`The UI, shortcuts, and MCP all control the player through one Command and Property system, as in mpv. App Intents are planned.`,
    },
    {
        title: msg`Interfaces apart from implementations`,
        body: msg`The core only defines interfaces and owns lifecycles. Decoding, rendering, and output are replaceable modules.`,
    },
    {
        title: msg`Measurable`,
        body: msg`Every stage has signposts and counters, and performance decisions follow benchmark data.`,
        link: { to: "/benchmark", label: msg`See the benchmarks` },
    },
];

function SectionHeading({
    id,
    index,
    eyebrow,
    title,
    description,
    aside,
}: {
    id: string;
    index: number;
    eyebrow: string;
    title: string;
    description?: string;
    aside?: ReactNode;
}) {
    return (
        <div className="flex flex-wrap items-end justify-between gap-x-8 gap-y-4">
            <div className="max-w-2xl">
                <p className="text-muted-foreground font-mono text-xs tracking-wider">
                    {String(index).padStart(2, "0")}
                    <span className="ms-4">{eyebrow}</span>
                </p>
                <h2 id={id} className="mt-4 text-3xl font-semibold tracking-tight text-balance break-keep sm:text-4xl">
                    {title}
                </h2>
                {description && <p className="text-muted-foreground mt-3 text-pretty">{description}</p>}
            </div>
            {aside}
        </div>
    );
}

function Home() {
    const { progress, compete, engine } = Route.useLoaderData();
    const { locale } = Route.useRouteContext();
    const { t, i18n } = useLingui();
    const done = progress.reduce((sum, group) => sum + group.done, 0);
    const clip = compete?.clip;
    const rivals = compete && formatList(locale, compete.rivals);
    const references = compete && formatList(locale, compete.references);
    const total = progress.reduce((sum, group) => sum + group.total, 0);
    return (
        <main>
            <section className="border-b">
                <div className="mx-auto max-w-6xl px-6 pt-10 pb-16 sm:pt-14 sm:pb-20">
                    <div className="text-muted-foreground flex flex-wrap justify-between gap-x-6 gap-y-1 font-mono text-xs tracking-wider">
                        <span>{released ? `v${version}` : <Trans>Not released yet</Trans>}</span>
                        <span>
                            <Trans>Requires macOS 26 · Apple Silicon</Trans>
                        </span>
                    </div>
                    <h1 className="-ms-1 mt-10 text-7xl font-semibold tracking-tighter sm:text-8xl lg:text-9xl">
                        Flow
                    </h1>
                    <p className="text-muted-foreground mt-5 text-xl text-balance sm:text-2xl">{taglines[locale]}</p>
                    <div className="mt-8 flex flex-wrap items-center gap-3">
                        {released && (
                            <a href={downloadUrl} className={buttonVariants({ size: "lg" })}>
                                <DownloadIcon />
                                <Trans>Download Flow {version}</Trans>
                            </a>
                        )}
                        <Button
                            size="lg"
                            variant={released ? "outline" : "default"}
                            render={<Link to="/docs/$" params={{ _splat: "" }} />}
                        >
                            <Trans>Read the docs</Trans>
                            <ArrowRightIcon />
                        </Button>
                        <div className="bg-card flex max-w-full items-center gap-2 rounded-lg border py-1 ps-4 pe-1 font-mono text-sm shadow-xs/5">
                            <span className="text-muted-foreground self-start py-px leading-6 select-none">$</span>
                            {/* Wraps instead of truncating, so phones show the whole command. */}
                            <code className="min-w-0 py-px leading-6 wrap-anywhere">{brewCommand}</code>
                            <CopyButton
                                text={() => brewCommand}
                                label={t`Copy command`}
                                variant="ghost"
                                size="icon-sm"
                            />
                        </div>
                    </div>
                    <div className="mt-14 sm:mt-20">
                        <SignalPath />
                    </div>
                </div>
            </section>

            {compete && (
                <section aria-labelledby="compete" className="border-b">
                    <div className="mx-auto max-w-6xl px-6 py-20">
                        <SectionHeading
                            id="compete"
                            index={2}
                            eyebrow={t`Measured`}
                            title={t`Runs light.`}
                            description={
                                compete.references.length > 0
                                    ? t`Playing the same ${clip} video as ${rivals}. ${references} does far less and is only a reference.`
                                    : t`Playing the same ${clip} video as ${rivals}.`
                            }
                            aside={<ArrowLink to="/docs/$" splat="compete" label={t`Full comparison`} />}
                        />
                        <div className="mt-12">
                            <CompeteChart hero={compete} />
                        </div>
                    </div>
                </section>
            )}

            <section aria-labelledby="pipeline" className="border-b">
                <div className="mx-auto max-w-6xl px-6 py-20">
                    <SectionHeading
                        id="pipeline"
                        index={compete ? 3 : 2}
                        eyebrow={t`Data flow`}
                        title={t`Goes with the flow.`}
                        description={t`From decoding to the screen, the CPU touches no pixel. Solid is implemented, outline is planned, and the numbers refer to the principles below.`}
                        aside={<ArrowLink to="/docs/$" splat="architecture" label={t`Architecture`} />}
                    />
                    <div className="mt-12">
                        <Pipeline engine={engine} />
                    </div>
                    <ul className="mt-16 grid gap-x-10 gap-y-10 sm:grid-cols-2 lg:grid-cols-3">
                        {principles.map(({ title, body, link }, i) => (
                            <li key={title.id} className="flex flex-col gap-2 border-t pt-5">
                                <h3 className="flex items-center gap-3 font-medium">
                                    {i < 3 ? (
                                        <Marker n={i + 1} />
                                    ) : (
                                        <span
                                            aria-hidden="true"
                                            className="text-muted-foreground w-5 font-mono text-[11px] tabular-nums"
                                        >
                                            {String(i + 1).padStart(2, "0")}
                                        </span>
                                    )}
                                    {i18n._(title)}
                                </h3>
                                <p className="text-muted-foreground ps-8 text-sm leading-6">{i18n._(body)}</p>
                                {link && (
                                    <Link to={link.to} className={cn("ms-8 self-start", arrowLinkClass)}>
                                        {i18n._(link.label)}
                                        <ArrowRightIcon className="size-3.5" aria-hidden="true" />
                                    </Link>
                                )}
                            </li>
                        ))}
                    </ul>
                </div>
            </section>

            <section aria-labelledby="progress">
                <div className="mx-auto max-w-6xl px-6 py-20">
                    <SectionHeading
                        id="progress"
                        index={compete ? 4 : 3}
                        eyebrow={t`Progress`}
                        title={t`To be continued.`}
                        description={t`${done} of ${total} requirements are done. Each bar is one requirement.`}
                        aside={<ArrowLink to="/docs/$" splat="requirements" label={t`Requirements`} />}
                    />
                    <div className="mt-12">
                        <Progress groups={progress} />
                    </div>
                </div>
            </section>
        </main>
    );
}

// 20 px of text; the padding makes a 36 px target without moving the layout.
const arrowLinkClass =
    "-my-2 inline-flex items-center gap-1 rounded-sm py-2 text-sm font-medium underline-offset-4 hover:underline";

function ArrowLink({ to, splat, label }: { to: "/docs/$"; splat: string; label: string }) {
    return (
        <Link to={to} params={{ _splat: splat }} className={arrowLinkClass}>
            {label}
            <ArrowRightIcon className="size-3.5" aria-hidden="true" />
        </Link>
    );
}
