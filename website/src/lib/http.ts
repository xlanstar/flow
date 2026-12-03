/** Content types of DESIGN.md §8; the Worker sets the same for deployed files. */
export const markdownType = "text/markdown; charset=utf-8";
export const plainTextType = "text/plain; charset=utf-8";

export function textResponse(body: string, type = plainTextType): Response {
    return new Response(body, { headers: { "Content-Type": type } });
}

export function markdownResponse(body: string): Response {
    return textResponse(body, markdownType);
}
