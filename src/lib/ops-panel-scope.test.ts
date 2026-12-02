import { readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";

const css = readFileSync(join(process.cwd(), "src/app/globals.css"), "utf8");

describe("operations panel scope follows the app theme", () => {
  const start = css.indexOf('html[data-mode="dark"] .ops-panel {');
  const block = css.slice(start, css.indexOf("\n}", start));

  it("no longer paints its own warm ground or surfaces", () => {
    expect(start).toBeGreaterThan(-1);
    for (const token of ["background", "foreground", "card", "card-2", "border", "muted", "muted-foreground", "secondary", "accent"]) {
      expect(block).not.toMatch(new RegExp(`--${token}:`));
    }
    expect(block).not.toMatch(/#[0-9a-f]{6}/i);
  });

  it("derives the field border, placeholder and active border from the theme", () => {
    expect(block).toMatch(/--input:\s*color-mix\(in oklch, var\(--foreground\) \d+%, var\(--background\)\);/);
    expect(block).toMatch(/--ops-placeholder:\s*var\(--muted-foreground\);/);
    expect(block).toMatch(/--ops-active-border:\s*var\(--primary\);/);
  });
});
