import { Link } from "@tanstack/react-router";

import { repoUrl } from "@/lib/site";
import { llmsUrl } from "@/lib/urls";

import { Mark } from "./logo";

// WCAG 2.5.8: 24px targets once links wrap on phones.
const linkClass =
    "inline-flex min-h-6 items-center rounded-sm text-muted-foreground transition-colors hover:text-foreground";

export function Footer() {
    return (
        <footer className="border-t">
            <div className="mx-auto flex max-w-screen-2xl flex-col gap-4 px-4 py-8 text-sm sm:flex-row sm:items-center sm:justify-between sm:px-6">
                <p className="text-muted-foreground flex items-center gap-2">
                    <Mark className="text-foreground size-4" />
                    Flow · Apache-2.0
                </p>
                <nav aria-label="頁尾" className="flex flex-wrap gap-x-5 gap-y-1">
                    <a href={repoUrl} className={linkClass} target="_blank" rel="noopener noreferrer">
                        GitHub
                    </a>
                    <Link to="/docs/$" params={{ _splat: "" }} className={linkClass}>
                        文件
                    </Link>
                    <Link to="/benchmark" className={linkClass}>
                        Benchmark
                    </Link>
                    <Link to="/modules" className={linkClass}>
                        模組
                    </Link>
                    <a href={llmsUrl} className={linkClass}>
                        llms.txt
                    </a>
                    <a
                        href={`${repoUrl}/blob/main/LICENSE`}
                        className={linkClass}
                        target="_blank"
                        rel="noopener noreferrer"
                    >
                        授權
                    </a>
                </nav>
            </div>
        </footer>
    );
}
