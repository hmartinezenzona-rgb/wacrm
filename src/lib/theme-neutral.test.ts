import { readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { THEME_IDS, THEMES } from "@/lib/themes";

const css = readFileSync(join(process.cwd(), "src/app/globals.css"), "utf8");

const blockOf = (selector: string) => {
  const start = css.indexOf(`${selector} {`);
  expect(start, `block ${selector}`).toBeGreaterThan(-1);
  return css.slice(start, css.indexOf("\n}", start));
};

// Untinted greys: chroma 0, or a white/black overlay.
const UNTINTED = /^(oklch\([\d.]+ 0 0( \/ [\d.]+%?)?\)|oklch\(1 0 0 \/ \d+%\))$/;
const NEUTRAL_TOKENS = ["background", "card", "card-2", "lane", "popover", "secondary", "muted", "muted-foreground", "accent", "border", "input", "sidebar", "sidebar-foreground", "sidebar-accent", "sidebar-border"];

const tokenValue = (block: string, token: string) => block.match(new RegExp(`--${token}:\\s*([^;]+);`))?.[1].trim();

describe("neutral theme (shadcn greys, violet accent)", () => {
  it("is in the catalog after the accent themes, with the violet swatch", () => {
    expect(THEME_IDS).toContain("neutral");
    const meta = THEMES.find((theme) => theme.id === "neutral")!;
    expect(meta.name).toBe("Neutral");
    expect(meta.swatch).toBe("oklch(0.526 0.247 293)");
  });

  it.each([
    ['html[data-theme="neutral"]:not([data-mode="light"])', "dark"],
    ['html[data-theme="neutral"][data-mode="light"]', "light"],
  ])("%s uses untinted greys (%s mode)", (selector) => {
    const block = blockOf(selector);
    for (const token of NEUTRAL_TOKENS) {
      expect(tokenValue(block, token), `--${token}`).toMatch(UNTINTED);
    }
  });

  it("keeps violet as the accent", () => {
    const block = blockOf('html[data-theme="neutral"]');
    expect(tokenValue(block, "primary")).toBe("oklch(0.526 0.247 293)");
    expect(tokenValue(block, "ring")).toBe("oklch(0.526 0.247 293)");
  });

  it("sets the whole app in Geist", () => {
    const block = blockOf('html[data-theme="neutral"]');
    expect(tokenValue(block, "font-sans")).toBe("var(--font-geist)");
  });
});
