import { linkOptions } from "@tanstack/react-router";

/** The pages of the header, the mobile menu, and the footer. */
export const siteLinks = linkOptions([
    { to: "/docs/$", params: { _splat: "" }, label: "文件" },
    { to: "/benchmark", label: "Benchmark" },
    { to: "/modules", label: "模組" },
]);
