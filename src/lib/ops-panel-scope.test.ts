import { readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";

const css = readFileSync(join(process.cwd(), "src/app/globals.css"), "utf8");

describe("operations panel keeps the warm ground the owner chose", () => {
  const start = css.indexOf('html[data-mode="dark"] .ops-panel {');
  const block = css.slice(start, css.indexOf("\n}", start));

  it("repaints its own warm ground and surfaces inside the panel only", () => {
    expect(start).toBeGreaterThan(-1);
    expect(block).toMatch(/--background:\s*#0b0b0a;/);
    expect(block).toMatch(/--card:\s*#121211;/);
    expect(block).toMatch(/--card-2:\s*#171716;/);
    expect(block).toMatch(/--border:\s*#2a2926;/);
    expect(block).toMatch(/--foreground:\s*#faf9f5;/);
    expect(block).toMatch(/--muted-foreground:\s*#a3a197;/);
  });

  it("drops the accent-derived borders for the warm hairline", () => {
    expect(block).toMatch(/--ops-placeholder:\s*#7f7d75;/);
    expect(block).toMatch(/--ops-active-border:\s*#454136;/);
    expect(block).not.toMatch(/var\(--primary\)/);
  });
});
