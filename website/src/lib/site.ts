export const siteName = "Flow";
export const siteUrl = "https://flow.lanstar.dev";
export const tagline = "專為 Apple Silicon 打造的原生 macOS 影片播放器";
export const englishTagline = "A native macOS video player built for Apple Silicon";
export const repo = "xlanstar/flow";
export const repoUrl = `https://github.com/${repo}`;
export const docsIntro =
    "Guides, requirements, architecture, and benchmarks: the same files as docs/ in the repository.";
export const brewCommand = "brew install --cask xlanstar/tap/flow";

// `typeof` keeps modules loadable outside Vite (bun test, config files).
export const version = typeof __FLOW_VERSION__ === "string" ? __FLOW_VERSION__ : "0.0.0";
export const released = version !== "0.0.0";
export const gitRef = gitRefFor(version);
export const downloadUrl = `${repoUrl}/releases/download/v${version}/Flow-${version}.dmg`;

/** The ref whose files match a build of `marketingVersion`. */
export function gitRefFor(marketingVersion: string): string {
    return marketingVersion === "0.0.0" ? "main" : `v${marketingVersion}`;
}

/** A file of the repo on GitHub, at `ref`. */
export function githubBlob(path: string, ref = gitRef): string {
    return `${repoUrl}/blob/${ref}/${path}`;
}
