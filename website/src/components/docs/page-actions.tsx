import { Trans } from "@lingui/react/macro";
import { CheckIcon, CopyIcon, FileTextIcon, PencilIcon } from "lucide-react";

import { useCopy } from "@/components/copy-button";
import { Button } from "@/components/ui/button";
import { buttonVariants } from "@/components/ui/button-variants";

async function fetchText(url: string): Promise<string> {
    const response = await fetch(url);
    // Otherwise a 404 page would be copied as if it were the Markdown.
    if (!response.ok) throw new Error(`${response.status} ${url}`);
    return response.text();
}

export function PageActions({ markdownUrl, editUrl }: { markdownUrl: string; editUrl?: string }) {
    const [copied, copy] = useCopy();
    return (
        <div className="flex flex-wrap gap-2">
            <Button variant="outline" size="sm" onClick={() => copy(fetchText(markdownUrl))}>
                {copied ? <CheckIcon /> : <CopyIcon />}
                {copied ? <Trans>Copied</Trans> : <Trans>Copy Markdown</Trans>}
            </Button>
            <a
                href={markdownUrl}
                target="_blank"
                rel="noopener"
                className={buttonVariants({ variant: "outline", size: "sm" })}
            >
                <FileTextIcon />
                <Trans>Open .md</Trans>
            </a>
            {editUrl && (
                <a
                    href={editUrl}
                    target="_blank"
                    rel="noopener noreferrer"
                    className={buttonVariants({ variant: "ghost", size: "sm" })}
                >
                    <PencilIcon />
                    <Trans>Edit on GitHub</Trans>
                </a>
            )}
        </div>
    );
}
