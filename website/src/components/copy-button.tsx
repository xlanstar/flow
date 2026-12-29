import { useLingui } from "@lingui/react/macro";
import { CheckIcon, CopyIcon } from "lucide-react";
import { type ComponentProps, useState } from "react";

import { Button } from "@/components/ui/button";

/** Copies `text()` and confirms for a moment. */
export function useCopy(): [boolean, (text: string | Promise<string>) => void] {
    const [copied, setCopied] = useState(false);
    return [
        copied,
        (text) => {
            // A promise keeps Safari's user activation while the text loads.
            void navigator.clipboard
                .write([
                    new ClipboardItem({
                        "text/plain": Promise.resolve(text).then((t) => new Blob([t], { type: "text/plain" })),
                    }),
                ])
                .then(() => {
                    setCopied(true);
                    setTimeout(() => setCopied(false), 1500);
                });
        },
    ];
}

export function CopyButton({
    text,
    label,
    ...props
}: { text: () => string | Promise<string>; label?: string } & Omit<ComponentProps<typeof Button>, "onClick">) {
    const { t } = useLingui();
    const name = label ?? t`Copy`;
    const [copied, copy] = useCopy();
    return (
        <Button aria-label={copied ? t`Copied` : name} title={name} {...props} onClick={() => copy(text())}>
            {copied ? <CheckIcon /> : <CopyIcon />}
            {props.children}
        </Button>
    );
}
