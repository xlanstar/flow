import { Trans } from "@lingui/react/macro";
import { Link } from "@tanstack/react-router";
import { cn } from "cn";
import { InfoIcon } from "lucide-react";
import type { ComponentProps } from "react";

import { Alert, AlertDescription } from "@/components/ui/alert";
import { Checkbox } from "@/components/ui/checkbox";
import { Table as UiTable, TableCell, TableHead } from "@/components/ui/table";
import { textLinkClass } from "@/lib/utils";

import { Heading } from "./heading";
import { ScrollRegion } from "./scroll-region";

const anchorClass = cn(textLinkClass, "font-medium");

export function Anchor({ href = "", children, ...props }: ComponentProps<"a">) {
    if (href.startsWith("/")) {
        return (
            <Link to={href} className={anchorClass} {...props}>
                {children}
            </Link>
        );
    }
    const external = /^[a-z][a-z\d+.-]*:/i.test(href);
    return (
        <a
            href={href}
            className={anchorClass}
            {...(external ? { target: "_blank", rel: "noopener noreferrer" } : {})}
            {...props}
        >
            {children}
        </a>
    );
}

export function Input(props: ComponentProps<"input">) {
    if (props.type !== "checkbox") return <input {...props} />;
    // Visual only, so long task lists are not a run of tab stops; the state is read as text.
    // `li.task-list-item` leaves room for it (styles/app.css).
    return (
        <>
            <Checkbox
                checked={props.checked ?? false}
                readOnly
                aria-hidden
                tabIndex={-1}
                className="pointer-events-none absolute inset-s-0 top-1.5"
            />
            <span className="sr-only">{props.checked ? <Trans>Done:</Trans> : <Trans>Not done:</Trans>}</span>
        </>
    );
}

export function H2(props: ComponentProps<"h2">) {
    return <Heading as="h2" {...props} />;
}

export function H3(props: ComponentProps<"h3">) {
    return <Heading as="h3" {...props} />;
}

export function H4(props: ComponentProps<"h4">) {
    return <Heading as="h4" {...props} />;
}

export function Table({ children }: ComponentProps<"table">) {
    return <UiTable render={<ScrollRegion />}>{children}</UiTable>;
}

// An empty corner cell is not a header (axe empty-table-header).
export function Th({ align: _align, ...props }: ComponentProps<"th">) {
    return props.children ? <TableHead className="whitespace-nowrap" {...props} /> : <TableCell {...props} />;
}

export function Td({ align: _align, ...props }: ComponentProps<"td">) {
    return <TableCell className="min-w-28 align-top leading-6 whitespace-normal" {...props} />;
}

export function Blockquote({ children }: ComponentProps<"blockquote">) {
    return (
        <Alert variant="info" role="note">
            <InfoIcon />
            <AlertDescription className="[&_p]:my-0">{children}</AlertDescription>
        </Alert>
    );
}

export function Img({ alt = "", ...props }: ComponentProps<"img">) {
    return <img alt={alt} loading="lazy" decoding="async" className="h-auto max-w-full rounded-xl border" {...props} />;
}
