import { useLingui } from "@lingui/react/macro";
import { cn } from "cn";
import { LinkIcon } from "lucide-react";
import type { ComponentProps } from "react";

const styles = {
    h2: "mt-12 mb-4 scroll-mt-20 text-balance font-semibold text-2xl tracking-tight",
    h3: "mt-9 mb-3 scroll-mt-20 text-balance font-semibold text-lg tracking-tight",
    h4: "mt-7 mb-2 scroll-mt-20 text-balance font-semibold text-base",
};

export function Heading({
    as: Tag,
    id,
    className,
    children,
    ...props
}: { as: keyof typeof styles } & ComponentProps<"h2">) {
    const { t } = useLingui();
    return (
        <Tag id={id} className={cn("group", styles[Tag], className)} {...props}>
            {children}
            {id && (
                <a
                    href={`#${id}`}
                    aria-label={t`Link to this section`}
                    className="text-muted-foreground hover:text-foreground ms-2 inline-flex align-middle opacity-0 transition-opacity group-hover:opacity-100 focus-visible:opacity-100"
                >
                    <LinkIcon className="size-4" />
                </a>
            )}
        </Tag>
    );
}
