import { expect, test } from "bun:test";

import { parseRequirements } from "./requirements";

test("counts tasks per section", () => {
    const markdown = [
        "# Title",
        "",
        "> intro",
        "",
        "## PLAY Playback",
        "",
        "- [x] PLAY-01 a",
        "- [ ] PLAY-02 b",
        "- [ ] PLAY-03 c — unplanned",
        "",
        "## UI Interface",
        "- [X] UI-01 c `settings.json`",
        "- [ ] no id",
        "## Empty",
    ].join("\n");
    expect(parseRequirements(markdown)).toEqual([
        {
            code: "PLAY",
            name: "Playback",
            heading: "PLAY Playback",
            done: 1,
            total: 3,
            items: [
                { id: "PLAY-01", text: "a", done: true, unplanned: false },
                { id: "PLAY-02", text: "b", done: false, unplanned: false },
                { id: "PLAY-03", text: "c", done: false, unplanned: true },
            ],
        },
        {
            code: "UI",
            name: "Interface",
            heading: "UI Interface",
            done: 1,
            total: 2,
            items: [
                { id: "UI-01", text: "c `settings.json`", done: true, unplanned: false },
                { id: "", text: "no id", done: false, unplanned: false },
            ],
        },
    ]);
});
