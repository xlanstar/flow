import type { Locale } from "./locale.ts";

// A fixed zone, so prerendered pages do not depend on the zone of the build machine.
const timeZone = "Asia/Taipei";

/** `2026-11-03`. */
export const isoDate = new Intl.DateTimeFormat("sv-SE", { timeZone });

const formats = (locale: string) => ({
    /** `11/3`. */
    monthDay: new Intl.DateTimeFormat(locale, { month: "numeric", day: "numeric", timeZone }),
    /** `04:00`. */
    hourMinute: new Intl.DateTimeFormat(locale, {
        hour: "2-digit",
        minute: "2-digit",
        hourCycle: "h23",
        timeZone,
    }),
    /** `2026/11/3 04:00`. */
    shortDateTime: new Intl.DateTimeFormat(locale, {
        dateStyle: "short",
        timeStyle: "short",
        hourCycle: "h23",
        timeZone,
    }),
    /** Date and time, the date in the medium style. */
    mediumDateTime: new Intl.DateTimeFormat(locale, {
        dateStyle: "medium",
        timeStyle: "short",
        hourCycle: "h23",
        timeZone,
    }),
});

const byLocale: Record<Locale, ReturnType<typeof formats>> = { en: formats("en-US"), "zh-TW": formats("zh-TW") };

/** Date formats of `locale`, as `i18n.locale` gives it. */
export function dateFormats(locale: string): ReturnType<typeof formats> {
    return byLocale[locale as Locale];
}
