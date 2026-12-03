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
import type { RequirementGroup } from "@/lib/requirements";
import { pageHead } from "@/lib/seo";
import { brewCommand, downloadUrl, released, tagline, version } from "@/lib/site";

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
    head: () =>
        pageHead({
            description: `${tagline}：zero-copy、Metal 4 與可擴充的影像處理管線。`,
            path: "/",
        }),
    component: Home,
});

/** The first three are numbered on the data flow diagram. */
const principles: {
    title: string;
    body: string;
    link?: { to: "/benchmark"; label: string };
}[] = [
    {
        title: "Zero-copy",
        body: "解碼輸出到顯示全程停留在 IOSurface、CVPixelBuffer 與 MTLTexture，不在 CPU 端搬運像素。",
    },
    {
        title: "Metal 4",
        body: "以 MTL4CommandQueue 與 Argument Table 低開銷提交，搭配 VideoToolbox 硬體解碼；軟解備援規劃中。",
    },
    {
        title: "Frame Graph",
        body: "影像處理以 Frame Graph 與 Display Graph 表達，目前以單一 pass 完成顯示；縮放、銳化、HDR 與 AI 增強等可排序的節點規劃中。",
    },
    {
        title: "Command／Property",
        body: "UI、快捷鍵與 MCP 都透過同一套 Command／Property 系統操作播放器，借鏡 mpv；App Intents 規劃中。",
    },
    {
        title: "介面與實作分離",
        body: "核心只定義介面並掌管生命週期；解碼、渲染、輸出都是可替換的模組。",
    },
    {
        title: "可量測",
        body: "每個階段都有 signpost 與計數器，效能決策以 benchmark 數據為準。",
        link: { to: "/benchmark", label: "查看 Benchmark" },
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
    const done = progress.reduce((sum, group) => sum + group.done, 0);
    const total = progress.reduce((sum, group) => sum + group.total, 0);
    return (
        <main>
            <section className="border-b">
                <div className="mx-auto max-w-6xl px-6 pt-10 pb-16 sm:pt-14 sm:pb-20">
                    <div className="text-muted-foreground flex flex-wrap justify-between gap-x-6 gap-y-1 font-mono text-xs tracking-wider">
                        <span>{released ? `v${version}` : "尚未發行"}</span>
                        <span>需要 macOS 26 · Apple Silicon</span>
                    </div>
                    <h1 className="-ms-1 mt-10 text-7xl font-semibold tracking-tighter sm:text-8xl lg:text-9xl">
                        Flow
                    </h1>
                    <p className="text-muted-foreground mt-5 text-xl text-balance sm:text-2xl">{tagline}</p>
                    <div className="mt-8 flex flex-wrap items-center gap-3">
                        {released && (
                            <a href={downloadUrl} className={buttonVariants({ size: "lg" })}>
                                <DownloadIcon />
                                下載 Flow {version}
                            </a>
                        )}
                        <Button
                            size="lg"
                            variant={released ? "outline" : "default"}
                            render={<Link to="/docs/$" params={{ _splat: "" }} />}
                        >
                            閱讀文件
                            <ArrowRightIcon />
                        </Button>
                        <div className="bg-card flex max-w-full items-center gap-2 rounded-lg border py-1 ps-4 pe-1 font-mono text-sm shadow-xs/5">
                            <span className="text-muted-foreground self-start py-px leading-6 select-none">$</span>
                            {/* Wraps instead of truncating, so phones show the whole command. */}
                            <code className="min-w-0 py-px leading-6 wrap-anywhere">{brewCommand}</code>
                            <CopyButton text={() => brewCommand} label="複製指令" variant="ghost" size="icon-sm" />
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
                            eyebrow="實測"
                            title="細水長流。"
                            description={`與 ${compete.rivals.join("、")} 播放同一段 ${compete.clip}${compete.references.length > 0 ? `；${compete.references.join("、")} 功能少得多，僅供參考` : ""}。`}
                            aside={<ArrowLink to="/docs/$" splat="compete" label="完整比較" />}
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
                        eyebrow="資料流"
                        title="行雲流水。"
                        description="從解碼到上屏，CPU 不碰任何一個像素。實心為已實作，輪廓為規劃中，編號對應下方的設計原則。"
                        aside={<ArrowLink to="/docs/$" splat="architecture" label="架構" />}
                    />
                    <div className="mt-12">
                        <Pipeline engine={engine} />
                    </div>
                    <ul className="mt-16 grid gap-x-10 gap-y-10 sm:grid-cols-2 lg:grid-cols-3">
                        {principles.map(({ title, body, link }, i) => (
                            <li key={title} className="flex flex-col gap-2 border-t pt-5">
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
                                    {title}
                                </h3>
                                <p className="text-muted-foreground ps-8 text-sm leading-6">{body}</p>
                                {link && (
                                    <Link to={link.to} className={cn("ms-8 self-start", arrowLinkClass)}>
                                        {link.label}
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
                        eyebrow="進度"
                        title="未完待續。"
                        description={`需求清單已完成 ${done}／${total} 項，每一條代表一項需求。`}
                        aside={<ArrowLink to="/docs/$" splat="requirements" label="需求清單" />}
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
