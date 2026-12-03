import { expect, test } from "bun:test";

import { type NavPage, type NavSection, neighbours, navPages } from "./nav";

const page = (slug: string, pages: NavPage[] = []): NavPage => ({ slug, name: slug, description: "", pages });
const nav: NavSection[] = [
    { title: "A", pages: [page("a")] },
    { title: "B", pages: [page("b", [page("b/x"), page("b/y")]), page("c")] },
];

test("nested pages follow their parent in reading order", () => {
    expect(navPages(nav).map(({ slug }) => slug)).toEqual(["a", "b", "b/x", "b/y", "c"]);
});

test("neighbours cross into and out of nested pages", () => {
    expect(neighbours(nav, "b")).toMatchObject({ previous: { slug: "a" }, next: { slug: "b/x" } });
    expect(neighbours(nav, "b/y")).toMatchObject({ previous: { slug: "b/x" }, next: { slug: "c" } });
});
