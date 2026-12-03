import { expect, test } from "bun:test";

import { pageHead } from "./seo";
import { siteUrl } from "./site";

const meta = (key: string) => {
    const tags = pageHead({ title: "架構", description: "說明", path: "/docs/architecture" });
    return tags.meta.find((tag) => ("property" in tag && tag.property === key) || ("name" in tag && tag.name === key));
};

test("X card mirrors Open Graph", () => {
    expect(meta("twitter:card")?.content).toBe("summary_large_image");
    for (const key of ["title", "description", "image", "image:alt"]) {
        expect(meta(`twitter:${key}`)?.content).toBe(meta(`og:${key}`)!.content);
    }
    expect(meta("twitter:title")?.content).toBe("架構 · Flow");
    expect(meta("twitter:image")?.content).toBe(`${siteUrl}/og.png`);
});

test("og:image declares its size", () => {
    expect(meta("og:image:width")?.content).toBe("1200");
    expect(meta("og:image:height")?.content).toBe("630");
});
