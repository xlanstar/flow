import { Link } from "@tanstack/react-router";
import { BookOpenIcon, CodeIcon, DownloadIcon, PackageIcon } from "lucide-react";

import { GitHubIcon } from "@/components/site/github-icon";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Empty, EmptyDescription, EmptyHeader, EmptyMedia, EmptyTitle } from "@/components/ui/empty";
import { type Catalog, type CatalogEntry, displayUrl, sortedModules } from "@/lib/modules/catalog";
import { githubBlob } from "@/lib/site";
import { textLinkClass } from "@/lib/utils";

const catalogFile = githubBlob("community/modules.json", "main");

/** `/modules`: Community Modules, by name, with how to install and submit one. */
export function ModulesPage({ catalog }: { catalog: Catalog }) {
    const modules = sortedModules(catalog);
    return (
        <main className="mx-auto w-full max-w-screen-lg px-4 py-10 sm:px-6">
            <header className="flex flex-col gap-3">
                <h1 className="text-3xl font-semibold tracking-tight sm:text-4xl">Community Modules</h1>
                <p className="text-muted-foreground max-w-prose">
                    社群開發的 Flow 模組，以 PR 審查後列入，每個模組釘住版本與 SHA-256。在 Flow 的「設定 ›
                    模組」安裝，或下載 <code>.flowmodule</code> 後以 Flow 開啟。模組在 Flow
                    的行程中以其權限執行，只安裝你信任的模組。
                </p>
                <div className="flex flex-wrap gap-x-4 gap-y-1 text-sm">
                    <Link
                        to="/docs/$"
                        params={{ _splat: "module-sdk" }}
                        hash="community-modules"
                        className={`inline-flex items-center gap-1.5 ${textLinkClass}`}
                    >
                        <BookOpenIcon className="size-4" aria-hidden />
                        開發與提交模組
                    </Link>
                    <a href={catalogFile} className={`inline-flex items-center gap-1.5 ${textLinkClass}`}>
                        <GitHubIcon className="size-4" />
                        community/modules.json
                    </a>
                </div>
            </header>
            {modules.length > 0 ? (
                <ul className="mt-8 grid gap-4 sm:grid-cols-2">
                    {modules.map((module) => (
                        <li key={module.id}>
                            <ModuleCard module={module} />
                        </li>
                    ))}
                </ul>
            ) : (
                <Empty className="mt-16">
                    <EmptyHeader>
                        <EmptyMedia variant="icon">
                            <PackageIcon />
                        </EmptyMedia>
                        <EmptyTitle>尚無模組</EmptyTitle>
                        <EmptyDescription>以 PR 把模組加入 community/modules.json 後，會出現在這裡。</EmptyDescription>
                    </EmptyHeader>
                </Empty>
            )}
        </main>
    );
}

function ModuleCard({ module }: { module: CatalogEntry }) {
    return (
        <Card className="h-full">
            <CardHeader>
                <CardTitle>
                    <h2>{module.name}</h2>
                </CardTitle>
                <CardDescription>{module.description}</CardDescription>
            </CardHeader>
            <CardPanel className="flex flex-col gap-3 text-sm">
                <dl className="grid grid-cols-[auto_1fr] gap-x-4 gap-y-1">
                    <dt className="text-muted-foreground">ID</dt>
                    <dd className="font-mono break-all">{module.id}</dd>
                    <dt className="text-muted-foreground">版本</dt>
                    <dd className="font-mono">
                        {module.version}（ABI {module.abi}）
                    </dd>
                    <dt className="text-muted-foreground">授權</dt>
                    <dd>{module.license}</dd>
                    <dt className="text-muted-foreground">SHA-256</dt>
                    <dd className="font-mono text-xs break-all">{module.sha256}</dd>
                </dl>
                <div className="flex flex-wrap gap-x-4 gap-y-1">
                    <a
                        href={module.repository}
                        rel="noopener"
                        className={`inline-flex items-center gap-1.5 break-all ${textLinkClass}`}
                    >
                        {new URL(module.repository).hostname === "github.com" ? (
                            <GitHubIcon className="size-4 shrink-0" />
                        ) : (
                            <CodeIcon className="size-4 shrink-0" aria-hidden />
                        )}
                        {displayUrl(module.repository)}
                    </a>
                    <a href={module.url} rel="noopener" className={`inline-flex items-center gap-1.5 ${textLinkClass}`}>
                        <DownloadIcon className="size-4 shrink-0" aria-hidden />
                        下載 .flowmodule
                    </a>
                </div>
            </CardPanel>
        </Card>
    );
}
