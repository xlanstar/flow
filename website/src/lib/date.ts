// A fixed zone, so prerendered pages do not depend on the zone of the build machine.
const timeZone = "Asia/Taipei";

/** `2026-11-03`. */
export const isoDate = new Intl.DateTimeFormat("sv-SE", { timeZone });

/** `11/3`. */
export const monthDay = new Intl.DateTimeFormat("zh-TW", { month: "numeric", day: "numeric", timeZone });

/** `04:00`. */
export const hourMinute = new Intl.DateTimeFormat("zh-TW", {
    hour: "2-digit",
    minute: "2-digit",
    hourCycle: "h23",
    timeZone,
});

/** `2026/11/3 04:00`. */
export const shortDateTime = new Intl.DateTimeFormat("zh-TW", {
    dateStyle: "short",
    timeStyle: "short",
    hourCycle: "h23",
    timeZone,
});

/** Date and time, the date in the medium style. */
export const mediumDateTime = new Intl.DateTimeFormat("zh-TW", {
    dateStyle: "medium",
    timeStyle: "short",
    hourCycle: "h23",
    timeZone,
});
