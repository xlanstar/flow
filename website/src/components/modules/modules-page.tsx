import { Trans, useLingui } from "@lingui/react/macro";
import { Link } from "@tanstack/react-router";
import { BookOpenIcon, CodeIcon, DownloadIcon, PackageIcon } from "lucide-react";

import { GitHubIcon } from "@/components/site/github-icon";
import { buttonVariants } from "@/components/ui/button-variants";
import { Card, CardAction, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Empty, EmptyDescription, EmptyHeader, EmptyMedia, EmptyTitle } from "@/components/ui/empty";
import type { CatalogEntry } from "@/lib/modules/catalog";
import { githubBlob } from "@/lib/site";
import { textLinkClass } from "@/lib/utils";

const catalogFile = githubBlob("community/modules.json", "main");

const iconLinkClass = `inline-flex items-center gap-1.5 [&>svg]:size-4 [&>svg]:shrink-0 ${textLinkClass}`;

/** `/modules`: Community Modules, to install in Flow or download. */
export function ModulesPage({ modules }: { modules: CatalogEntry[] }) {
    return (
        <main className="mx-auto w-full max-w-screen-lg px-4 py-10 sm:px-6">
            <header className="flex flex-col gap-3">
                <h1 className="text-3xl font-semibold tracking-tight sm:text-4xl">Community Modules</h1>
                <p className="text-muted-foreground max-w-prose">
                    <Trans>
                        Modules made by the community and reviewed before they are listed. They run with Flow's
                        permissions, so install only those you trust.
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
    const { t } = useLingui();
    // `<author>/<repo>` on GitHub, with the host elsewhere.
    const repository = module.repository.replace(/^https:\/\/(github\.com\/)?|\/$/g, "");
    const download = t`Download .flowmodule`;
    return (
        <Card className="h-full">
            <CardHeader>
                <CardTitle>
                    <h2>{module.name}</h2>
                </CardTitle>
                <CardDescription>{module.description}</CardDescription>
                <CardAction className="gap-2">
                    <a
                        href={module.url}
                        rel="noopener"
                        aria-label={`${download}: ${module.name}`}
                        title={download}
                        className={buttonVariants({ variant: "outline", size: "icon-sm" })}
                    >
                        <DownloadIcon />
                    </a>
                    {/* Flow downloads the module the list pins, then asks to confirm (docs/cli.md#install-a-module). */}
                    <a
                        href={`flow://install?id=${module.id}`}
                        aria-label={t`Install ${module.name} in Flow`}
                        className={buttonVariants({ size: "sm" })}
                    >
                        <Trans>Install</Trans>
                    </a>
                </CardAction>
            </CardHeader>
            <CardPanel className="flex items-center gap-x-4 text-sm">
                <span className="text-muted-foreground shrink-0 font-mono">v{module.version}</span>
                <a href={module.repository} rel="noopener" className={`${iconLinkClass} min-w-0`}>
                    {new URL(module.repository).hostname === "github.com" ? <GitHubIcon /> : <CodeIcon />}
                    <span className="truncate">{repository}</span>
                </a>
            </CardPanel>
        </Card>
    );
}
