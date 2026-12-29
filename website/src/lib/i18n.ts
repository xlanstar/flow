import { type I18n, type Messages, setupI18n } from "@lingui/core";
import localeChunks from "virtual:locale-chunks";

import type { Locale } from "./locale";

const catalogs = import.meta.glob<{ messages: Messages }>("../locales/*.po");

/** An instance per router, not a global one: prerendering draws pages of several locales at once. */
export async function loadI18n(locale: Locale): Promise<I18n> {
    const { messages } = await catalogs[`../locales/${locale}.po`]!();
    return setupI18n({ locale, messages: { [locale]: messages } });
}

/** The client chunk of a locale's messages, set only in prerender. */
export function localeChunk(locale: Locale): string | undefined {
    return localeChunks[locale];
}
