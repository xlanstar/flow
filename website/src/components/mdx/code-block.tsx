import { useLingui } from "@lingui/react/macro";
import { cn } from "cn";
import { type ComponentProps, useRef } from "react";

import { CopyButton } from "@/components/copy-button";

/** Shiki output with a copy button. */
export function CodeBlock({ className, children, ...props }: ComponentProps<"pre">) {
    const { t } = useLingui();
    const ref = useRef<HTMLPreElement>(null);
    return (
        <div className="group/code relative my-5">
            <pre
                ref={ref}
                className={cn(
                    "overflow-x-auto rounded-xl border bg-muted/50 p-4 font-mono text-[0.8125rem] leading-6",
                    className,
                )}
                {...props}
            >
                {children}
            </pre>
            <CopyButton
                text={() => ref.current?.querySelector("code")?.textContent ?? ""}
                label={t`Copy code`}
                variant="outline"
                size="icon-xs"
                className="absolute top-2.5 right-2.5 opacity-0 transition-opacity group-hover/code:opacity-100 focus-visible:opacity-100 pointer-coarse:opacity-100"
            />
        </div>
    );
}
