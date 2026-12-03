import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  ISOLATION_BASE_LINE,
  ISOLATION_TYPED,
  applyTypedChar,
  applyTypedText,
  createIsolationSimState,
  faultButtonLabel,
  finishIsolationFault,
  tickIsolationSim,
  triggerIsolationFault,
} from "../src/arch_interactive.ts";
import { highlightElixirLine } from "../src/highlight.ts";

describe("Architecture fault simulation", () => {
  it("queues same-loop keys while the language server is slow, and Minga draws each one", () => {
    let sim = triggerIsolationFault("slow_server");
    assert.equal(sim.view, "slow-during");
    sim = applyTypedText(sim, ISOLATION_TYPED);
    assert.equal(sim.mingaText, ISOLATION_BASE_LINE + ISOLATION_TYPED);
    assert.equal(sim.legacyText, ISOLATION_BASE_LINE);
    assert.equal(sim.legacyQueued, ISOLATION_TYPED.length);

    sim = tickIsolationSim(sim, 2900);
    assert.equal(sim.view, "slow-during");
    sim = tickIsolationSim(sim, 100);
    assert.equal(sim.view, "slow-after");
    assert.equal(sim.legacyText, sim.mingaText);
    assert.equal(sim.legacyQueued, 0);
  });

  it("ends the same-loop editor on a parser crash while Minga keeps the text and the keys", () => {
    let sim = triggerIsolationFault("parser_crash");
    assert.equal(sim.legacyDead, true);
    assert.equal(sim.view, "crash-during");
    sim = applyTypedChar(sim, "x");
    assert.equal(sim.mingaText, `${ISOLATION_BASE_LINE}x`);
    assert.equal(sim.legacyText, "");
    sim = finishIsolationFault(sim);
    assert.equal(sim.view, "crash-after");
    assert.equal(sim.legacyDead, true);
    assert.equal(sim.mingaText, `${ISOLATION_BASE_LINE}x`);
  });

  it("starts every fault from a fresh line and steps instead of counting down under reduced motion", () => {
    const rest = createIsolationSimState();
    assert.equal(faultButtonLabel(rest, "slow_server", false), "start");

    const running = triggerIsolationFault("slow_server");
    assert.equal(faultButtonLabel(running, "slow_server", false), "start");
    assert.equal(faultButtonLabel(running, "slow_server", true), "next");
    assert.equal(faultButtonLabel(running, "parser_crash", true), "start");

    const done = finishIsolationFault(applyTypedText(running, ISOLATION_TYPED));
    assert.equal(faultButtonLabel(done, "slow_server", true), "again");
    assert.equal(triggerIsolationFault("slow_server").mingaText, ISOLATION_BASE_LINE);
  });

  it("offers Run again when a run has ended, with or without reduced motion", () => {
    const done = finishIsolationFault(triggerIsolationFault("slow_server"));
    assert.equal(faultButtonLabel(done, "slow_server", false), "again");
    assert.equal(faultButtonLabel(done, "parser_crash", false), "start");
  });

  it("ignores ticks once a run has ended, and draws later keys in both editors", () => {
    const done = finishIsolationFault(applyTypedText(triggerIsolationFault("slow_server"), ISOLATION_TYPED));
    assert.deepEqual(tickIsolationSim(done, 5000), done);

    const later = applyTypedChar(done, "!");
    assert.equal(later.legacyText, `${ISOLATION_BASE_LINE}${ISOLATION_TYPED}!`);
    assert.equal(later.legacyText, later.mingaText);
    assert.equal(later.legacyQueued, 0);
  });

  it("renders Elixir highlighting", () => {
    const highlighted = highlightElixirLine('def foo, do: :ok # hi');
    assert.match(highlighted, /class="ckw">def<\/span>/);
    assert.match(highlighted, /class="cat">:ok<\/span>/);
    assert.match(highlighted, /class="ccm"># hi<\/span>/);
  });
});
