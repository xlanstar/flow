import { msg } from "@lingui/core/macro";
import { createFileRoute } from "@tanstack/react-router";

import { NotFound } from "@/components/site/not-found";

// Prerendered as 404.html, which Workers Static Assets serves for unknown paths.
export const Route = createFileRoute("/404")({
    head: ({ match }) => ({
        meta: [
            { title: `${match.context.i18n._(msg`Page not found`)} · Flow` },
            { name: "robots", content: "noindex" },
        ],
    }),
    component: NotFound,
});
