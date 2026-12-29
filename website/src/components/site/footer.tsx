import { Trans, useLingui } from "@lingui/react/macro";
import { Link } from "@tanstack/react-router";

import { repoUrl } from "@/lib/site";
import { llmsUrl } from "@/lib/urls";

import { Mark } from "./logo";
import { siteLinks } from "./site-links";

// WCAG 2.5.8: 24px targets once links wrap on phones.
const linkClass =
    "inline-flex min-h-6 items-center rounded-sm text-muted-foreground transition-colors hover:text-foreground";

export function Footer() {
    const { t, i18n } = useLingui();
    return (
        <footer className="border-t">
            <div className="mx-auto flex max-w-screen-2xl flex-col gap-4 px-4 py-8 text-sm sm:flex-row sm:items-center sm:justify-between sm:px-6">
                <p className="text-muted-foreground flex items-center gap-2">
                    <Mark className="text-foreground size-4" />
                    Flow · Apache-2.0
                </p>
                <nav aria-label={t`Footer`} className="flex flex-wrap gap-x-5 gap-y-1">
                    <a href={repoUrl} className={linkClass} target="_blank" rel="noopener noreferrer">
                        GitHub
                    </a>
                    {siteLinks.map(({ label, ...link }) => (
                        <Link key={label.id} {...link} className={linkClass}>
                            {i18n._(label)}
                        </Link>
                    ))}
                    <a href={llmsUrl} className={linkClass}>
                        llms.txt
                    </a>
                    <a
                        href={`${repoUrl}/blob/main/LICENSE`}
                        className={linkClass}
                        target="_blank"
                        rel="noopener noreferrer"
                    >
                        <Trans>License</Trans>
                    </a>
                </nav>
            </div>
        </footer>
    );
}
