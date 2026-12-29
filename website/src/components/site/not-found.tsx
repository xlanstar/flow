import { Trans } from "@lingui/react/macro";
import { Link } from "@tanstack/react-router";

import { Button } from "@/components/ui/button";

import { Mark } from "./logo";

export function NotFound() {
    return (
        <main className="mx-auto flex min-h-[60vh] max-w-md flex-col items-center justify-center gap-4 px-6 py-24 text-center">
            <Mark className="size-10 opacity-40" />
            <h1 className="text-2xl font-semibold tracking-tight">
                <Trans>Page not found</Trans>
            </h1>
            <p className="text-muted-foreground">
                <Trans>The address may be wrong, or the page has moved.</Trans>
            </p>
            <div className="flex gap-2">
                <Button render={<Link to="/" />}>
                    <Trans>Go to home page</Trans>
                </Button>
                <Button variant="outline" render={<Link to="/docs/$" params={{ _splat: "" }} />}>
                    <Trans>Docs</Trans>
                </Button>
            </div>
        </main>
    );
}
