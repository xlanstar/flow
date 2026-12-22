import * as v from "valibot";

/** `path: message` of each issue, on one line. */
export function describeIssues(issues: readonly v.BaseIssue<unknown>[]): string {
    return issues.map((issue) => `${v.getDotPath(issue) ?? "(root)"}: ${issue.message}`).join("; ");
}

/** Parses and checks JSON; throws naming `source` and each problem's path. */
export function parseJson<T>(text: string, source: string, schema: v.GenericSchema<unknown, T>): T {
    let json: unknown;
    try {
        json = JSON.parse(text);
    } catch (error) {
        throw new Error(`${source}: ${(error as Error).message}`, { cause: error });
    }
    const result = v.safeParse(schema, json);
    if (!result.success) throw new Error(`${source}: ${describeIssues(result.issues)}`);
    return result.output;
}
