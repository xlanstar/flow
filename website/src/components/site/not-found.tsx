import { Link } from "@tanstack/react-router";

import { Button } from "@/components/ui/button";

import { Mark } from "./logo";

export function NotFound() {
    return (
        <main className="mx-auto flex min-h-[60vh] max-w-md flex-col items-center justify-center gap-4 px-6 py-24 text-center">
            <Mark className="size-10 opacity-40" />
            <h1 className="text-2xl font-semibold tracking-tight">找不到頁面</h1>
            <p className="text-muted-foreground">網址可能有誤，或頁面已移動。</p>
            <div className="flex gap-2">
                <Button render={<Link to="/" />}>回到首頁</Button>
                <Button variant="outline" render={<Link to="/docs/$" params={{ _splat: "" }} />}>
                    文件
                </Button>
            </div>
        </main>
    );
}
