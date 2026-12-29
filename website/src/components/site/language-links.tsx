import { useLingui } from "@lingui/react";
import { useRouterState } from "@tanstack/react-router";
import { LanguagesIcon } from "lucide-react";
import type { MouseEvent } from "react";

import { buttonVariants } from "@/components/ui/button-variants";
import { htmlLang, type Locale, localeCookie, localeNames, locales, localizePath, stripLocale } from "@/lib/locale";

/**
 * The page in each other language. Plain links that load the page, as a router has one locale; following one also
 * tells the Worker to stop choosing by the browser's languages.
 */
export function LanguageLinks() {
    const { i18n } = useLingui();
    const pathname = useRouterState({ select: (state) => state.location.pathname });

    const choose = (event: MouseEvent<HTMLAnchorElement>, target: Locale) => {
        document.cookie = `${localeCookie}=${target}; Path=/; Max-Age=31536000; SameSite=Lax`;
        // Prerendered links lack the search and hash.
        const { pathname: path, search, hash } = window.location;
        event.currentTarget.href = `${localizePath(stripLocale(path), target)}${search}${hash}`;
    };

    return locales
        .filter((target) => target !== i18n.locale)
        .map((target) => (
            <a
                key={target}
                href={localizePath(pathname, target)}
                hrefLang={htmlLang[target]}
                lang={htmlLang[target]}
                title={localeNames[target]}
                onClick={(event) => choose(event, target)}
                className={buttonVariants({
                    variant: "ghost",
                    size: "sm",
                    className: "text-muted-foreground font-normal max-sm:size-8 max-sm:px-0",
                })}
            >
                <LanguagesIcon aria-hidden="true" className="sm:hidden" />
                <span className="max-sm:sr-only">{localeNames[target]}</span>
            </a>
        ));
}
