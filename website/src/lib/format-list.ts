/** `IINA, mpv, and VLC`; in Chinese `IINA、mpv 和 VLC`, spaced as Latin names are in the text around it. */
export function formatList(locale: string, items: readonly string[]): string {
    return new Intl.ListFormat(locale)
        .formatToParts(items)
        .map(({ type, value }) => (type === "literal" ? value.replace("和", " 和 ") : value))
        .join("");
}
