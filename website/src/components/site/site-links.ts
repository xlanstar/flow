import { msg } from "@lingui/core/macro";
import { linkOptions } from "@tanstack/react-router";

/** The pages of the header, the mobile menu, and the footer. */
export const siteLinks = linkOptions([
    { to: "/docs/$", params: { _splat: "" }, label: msg`Docs` },
    { to: "/benchmark", label: msg`Benchmark` },
    { to: "/modules", label: msg`Modules` },
]);
