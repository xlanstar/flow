import { Trans, useLingui } from "@lingui/react/macro";
import { createFileRoute, getRouteApi, Link } from "@tanstack/react-router";
import { ArrowLeftIcon, ArrowRightIcon } from "lucide-react";
import { use } from "react";

import { DocsLayout } from "@/components/docs/docs-layout";
import { PageActions } from "@/components/docs/page-actions";
import { Toc, TocCollapsible, TocProvider } from "@/components/docs/toc";
import { mdxComponents } from "@/components/mdx";
import { Card, CardDescription, CardHeader, CardTitle } from "@/components/ui/card";
import { docChunk, docPath, getDocModule } from "@/lib/doc-modules";
import { docInfo } from "@/lib/docs";
import { type NavPage, type NavSection, neighbours } from "@/lib/nav";
import { pageHead } from "@/lib/seo";
import { flattenPages } from "@/lib/sidebar";
import { docsIntro, githubBlob } from "@/lib/site";
import { docsUrl, markdownUrl } from "@/lib/urls";

export const Route = createFileRoute("/docs/$")({
    // A slug without a doc matches no route, so 404.html hydrates there as at any other missing URL.
    params: { parse: (params) => (!params._splat || docPath(params._splat) ? params : false) },
    // No server function: the doc chunk carries its title and description, so client navigation is one request.
    loader: async ({ params }) => {
        const slug = params._splat ?? "";
        if (!slug)
            return {
                slug,
                path: undefined,
                chunk: undefined,
                title: "Documentation",
                description: docsIntro,
                lead: docsIntro,
            };
        const path = docPath(slug)!;
        return { slug, path, chunk: docChunk(path), ...(await docInfo(getDocModule(path))) };
    },
    head: ({ loaderData, match }) => {
        if (!loaderData) return {};
        const head = pageHead({
            locale: match.context.locale,
            title: loaderData.title,
            description: loaderData.description,
            path: docsUrl(loaderData.slug),
            markdown: markdownUrl(loaderData.slug),
            translated: false,
        });
        // Hydration needs the chunk; without this it loads only after the entry runs.
        const { chunk } = loaderData;
        return chunk ? { ...head, links: [...head.links, { rel: "modulepreload", href: chunk }] } : head;
    },
    component: Page,
});

const rootRoute = getRouteApi("__root__");

function Page() {
    const { slug, path, title, lead } = Route.useLoaderData();
    const nav = rootRoute.useLoaderData();
    if (!path) return <Overview nav={nav} />;
    return <Doc nav={nav} slug={slug} path={path} title={title} lead={lead} />;
}

function Doc({
    nav,
    slug,
    path,
    title,
    lead,
}: {
    nav: NavSection[];
    slug: string;
    path: string;
    title: string;
    lead: string;
}) {
    const { t } = useLingui();
    const { previous, next } = neighbours(nav, slug);
    const header = (
        <header className="flex flex-col gap-4 border-b pb-8">
            <h1 lang="en" className="text-3xl font-semibold tracking-tight sm:text-4xl">
                {title}
            </h1>
            {lead && (
                <p lang="en" className="text-muted-foreground text-lg leading-relaxed whitespace-pre-line">
                    {lead}
                </p>
            )}
            <PageActions markdownUrl={markdownUrl(slug)} editUrl={githubBlob(`docs/${path}`, "main")} />
        </header>
    );
    const footer = (
        <nav aria-label={t`Previous and next page`} className="mt-16 grid gap-4 border-t pt-8 sm:grid-cols-2">
            {previous ? <Neighbour page={previous} direction="previous" /> : <span />}
            {next && <Neighbour page={next} direction="next" />}
        </nav>
    );
    const { body: MDX, load } = getDocModule(path);
    const { toc } = use(load());
    return (
        <TocProvider toc={toc}>
            <DocsLayout nav={nav} aside={<Toc toc={toc} />}>
                <article className="mx-auto max-w-3xl">
                    {header}
                    <div className="mt-8">
                        <TocCollapsible toc={toc} />
                    </div>
                    <div lang="en" className="prose mt-8">
                        <MDX components={mdxComponents} />
                    </div>
                    {footer}
                </article>
            </DocsLayout>
        </TocProvider>
    );
}

function Neighbour({ page, direction }: { page: NavPage; direction: "previous" | "next" }) {
    const Icon = direction === "previous" ? ArrowLeftIcon : ArrowRightIcon;
    return (
        <Link
            to="/docs/$"
            params={{ _splat: page.slug }}
            className={`group hover:bg-accent flex flex-col gap-1 rounded-xl border p-4 transition-colors ${direction === "next" ? "items-end text-end sm:col-start-2" : ""}`}
        >
            <span className="text-muted-foreground flex items-center gap-1 text-xs">
                {direction === "previous" && <Icon className="size-3.5" />}
                {direction === "previous" ? <Trans>Previous</Trans> : <Trans>Next</Trans>}
                {direction === "next" && <Icon className="size-3.5" />}
            </span>
            <span className="font-medium">{page.name}</span>
        </Link>
    );
}

function Overview({ nav }: { nav: readonly NavSection[] }) {
    return (
        <DocsLayout nav={nav}>
            <div lang="en" className="mx-auto max-w-3xl">
                <header className="flex flex-col gap-4 border-b pb-8">
                    <h1 className="text-3xl font-semibold tracking-tight sm:text-4xl">Documentation</h1>
                    <p className="text-muted-foreground text-lg">{docsIntro}</p>
                </header>
                {nav.map((section) => (
                    <section key={section.title} className="mt-10" aria-labelledby={`section-${section.title}`}>
                        <h2 id={`section-${section.title}`} className="mb-4 text-lg font-semibold">
                            {section.title}
                        </h2>
                        <ul className="grid gap-4 sm:grid-cols-2">
                            {flattenPages(section.pages).map((page) => (
                                <li key={page.slug}>
                                    <Link
                                        to="/docs/$"
                                        params={{ _splat: page.slug }}
                                        className="block h-full rounded-2xl"
                                    >
                                        <Card className="hover:bg-accent/50 h-full transition-colors">
                                            <CardHeader>
                                                <CardTitle>{page.name}</CardTitle>
                                                <CardDescription className="line-clamp-3">
                                                    {page.description}
                                                </CardDescription>
                                            </CardHeader>
                                        </Card>
                                    </Link>
                                </li>
                            ))}
                        </ul>
                    </section>
                ))}
            </div>
        </DocsLayout>
    );
}
