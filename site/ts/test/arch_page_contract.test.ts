import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { ISOLATION_VIEWS } from "../src/arch_interactive.ts";
import { readPageLab } from "./support/page_copy.ts";

/* The fault simulation reads its copy from the page by key. */

const faultLab = readPageLab("architecture.html", "data-arch-fault-map");
const faultDemo = faultLab.html;

describe("Architecture page contract", () => {
  it("has exactly one step of copy for every fault view", () => {
    assert.deepEqual([...faultLab.steps].sort(), [...ISOLATION_VIEWS].sort());
  });

  it("only shows fault elements for views the script can reach", () => {
    const tokens = faultLab.attr("data-iso-show").flatMap((v) => v.split(/\s+/));
    assert.ok(tokens.length > 0);
    for (const token of tokens) assert.ok((ISOLATION_VIEWS as readonly string[]).includes(token), token);
  });

  it("keeps the demo controls hidden until the script mounts", () => {
    assert.match(faultDemo, /data-iso-controls hidden/);
  });
});
