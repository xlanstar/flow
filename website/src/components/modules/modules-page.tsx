import { Trans } from "@lingui/react/macro";
import { Link } from "@tanstack/react-router";
import { BookOpenIcon, CodeIcon, DownloadIcon, PackageIcon } from "lucide-react";

import { GitHubIcon } from "@/components/site/github-icon";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Empty, EmptyDescription, EmptyHeader, EmptyMedia, EmptyTitle } from "@/components/ui/empty";
import type { CatalogEntry } from "@/lib/modules/catalog";
import { githubBlob } from "@/lib/site";
import { textLinkClass } from "@/lib/utils";

const catalogFile = githubBlob("community/modules.json", "main");

const iconLinkClass = `inline-flex items-center gap-1.5 [&>svg]:size-4 [&>svg]:shrink-0 ${textLinkClass}`;

/** `/modules`: Community Modules, with how to install and submit one. */
export function ModulesPage({ modules }: { modules: CatalogEntry[] }) {
    return (
        <main className="mx-auto w-full max-w-screen-lg px-4 py-10 sm:px-6">
            <header className="flex flex-col gap-3">
                <h1 className="text-3xl font-semibold tracking-tight sm:text-4xl">Community Modules</h1>
                <p className="text-muted-foreground max-w-prose">
                    <Trans>
                        Flow modules by the community, listed after a pull request review and pinned to a version and
                        its SHA-256. Install them in Flow (Settings › Modules), or download the <code>.flowmodule</code>{" "}
                        and open it with Flow. Modules run in Flow's process with its permissions, so install only those
                        you trust.
                    </Trans>
                </p>
                <div className="flex flex-wrap gap-x-4 gap-y-1 text-sm">
                    <Link
                        to="/docs/$"
                        params={{ _splat: "module-sdk" }}
                        hash="community-modules"
                        className={iconLinkClass}
                    >
                        <BookOpenIcon />
                        <Trans>Develop and submit modules</Trans>
                    </Link>
                    <a href={catalogFile} className={iconLinkClass}>
                        <GitHubIcon />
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
                        <EmptyTitle>
                            <Trans>No modules yet</Trans>
                        </EmptyTitle>
                        <EmptyDescription>
                            <Trans>Modules added to community/modules.json by pull request appear here.</Trans>
                        </EmptyDescription>
                    </EmptyHeader>
                </Empty>
            )}
        </main>
    );
}

function ModuleCard({ module }: { module: CatalogEntry }) {
    const repository = module.repository.replace(/^https:\/\/|\/$/g, "");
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
                    <dt className="text-muted-foreground">
                        <Trans>Version</Trans>
                    </dt>
                    <dd className="font-mono">
                        {module.version}（ABI {module.abi}）
                    </dd>
                    <dt className="text-muted-foreground">
                        <Trans>License</Trans>
                    </dt>
                    <dd>{module.license}</dd>
                    <dt className="text-muted-foreground">SHA-256</dt>
                    <dd className="font-mono text-xs break-all">{module.sha256}</dd>
                </dl>
                <div className="flex flex-wrap gap-x-4 gap-y-1">
                    <a href={module.repository} rel="noopener" className={`${iconLinkClass} break-all`}>
                        {new URL(module.repository).hostname === "github.com" ? <GitHubIcon /> : <CodeIcon />}
                        {repository}
                    </a>
                    <a href={module.url} rel="noopener" className={iconLinkClass}>
                        <DownloadIcon />
                        <Trans>Download .flowmodule</Trans>
                    </a>
                </div>
            </CardPanel>
        </Card>
    );
}
