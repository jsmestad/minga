/* Simulates a slow or failed tool in a same-loop editor and in Minga. All visible copy lives in site/architecture.html. */

import { renderElixirLineDom } from "./highlight.ts";

export type FaultKind = "slow_server" | "parser_crash";

/** Names the caption, badges and footers the page shows. Each value matches a `data-step` and `data-iso-show` key in the page. */
export const ISOLATION_VIEWS = ["rest", "slow-during", "slow-after", "crash-during", "crash-after"] as const;
export type IsolationView = (typeof ISOLATION_VIEWS)[number];

export type FaultButtonLabel = "start" | "next" | "again";

export interface IsolationSimState {
  readonly fault: FaultKind | null;
  readonly view: IsolationView;
  readonly remainingMs: number;
  readonly mingaText: string;
  readonly legacyText: string;
  readonly legacyQueued: number;
  readonly legacyDead: boolean;
}

export const ISOLATION_BASE_LINE = "def retry_after(429), do: 250";
export const ISOLATION_TYPED = " # retry";

const SLOW_SERVER_MS = 3000;
const PARSER_RESTART_MS = 2700;
const TYPE_INTERVAL_MS = 300;
const TICK_MS = 100;

export function createIsolationSimState(): IsolationSimState {
  return {
    fault: null,
    view: "rest",
    remainingMs: 0,
    mingaText: ISOLATION_BASE_LINE,
    legacyText: ISOLATION_BASE_LINE,
    legacyQueued: 0,
    legacyDead: false,
  };
}

/** Starts a fault from a fresh line, so a second run never inherits text from the first. */
export function triggerIsolationFault(kind: FaultKind): IsolationSimState {
  const fresh = createIsolationSimState();
  if (kind === "slow_server") {
    return { ...fresh, fault: kind, view: "slow-during", remainingMs: SLOW_SERVER_MS };
  }
  return { ...fresh, fault: kind, view: "crash-during", remainingMs: PARSER_RESTART_MS, legacyText: "", legacyDead: true };
}

/** One key reaches both editors. Minga always draws it; the same-loop editor queues it while frozen and drops it once dead. */
export function applyTypedChar(state: IsolationSimState, ch: string): IsolationSimState {
  const mingaText = state.mingaText + ch;
  if (state.legacyDead) return { ...state, mingaText };
  if (state.view === "slow-during") {
    return { ...state, mingaText, legacyQueued: state.legacyQueued + ch.length };
  }
  return { ...state, mingaText, legacyText: state.legacyText + ch };
}

export function applyTypedText(state: IsolationSimState, text: string): IsolationSimState {
  let next = state;
  for (const ch of text) next = applyTypedChar(next, ch);
  return next;
}

export function tickIsolationSim(state: IsolationSimState, deltaMs: number): IsolationSimState {
  if (state.remainingMs <= 0) return state;
  const remainingMs = Math.max(0, state.remainingMs - deltaMs);
  if (remainingMs > 0) return { ...state, remainingMs };
  if (state.fault === "slow_server") {
    return { ...state, view: "slow-after", remainingMs: 0, legacyText: state.mingaText, legacyQueued: 0 };
  }
  return { ...state, view: "crash-after", remainingMs: 0 };
}

/** Jumps to the end of the running fault. The reduced-motion path uses this instead of timers. */
export function finishIsolationFault(state: IsolationSimState): IsolationSimState {
  return tickIsolationSim(state, state.remainingMs);
}

export function faultButtonLabel(state: IsolationSimState, kind: FaultKind, reducedMotion: boolean): FaultButtonLabel {
  if (state.fault !== kind) return "start";
  if (state.remainingMs > 0) return reducedMotion ? "next" : "start";
  return "again";
}

function prefersReducedMotion(): boolean {
  return typeof window.matchMedia === "function" && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
}

/** Shows the elements whose space-separated `attr` list names `key` and hides the rest. Elements stay in the document, so a focused control is never replaced. */
function showOnly(root: HTMLElement, attr: string, key: string): void {
  for (const el of root.querySelectorAll<HTMLElement>(`[${attr}]`)) {
    const keys = (el.getAttribute(attr) ?? "").split(/\s+/);
    el.hidden = !keys.includes(key);
  }
}

/** Copies one step's page copy into the live caption and hides the static list. When the page has no such step, it shows the static list again instead of leaving a stale caption, and reports the key. */
function showStep(steps: HTMLElement | null, caption: HTMLElement | null, key: string): void {
  const source = steps?.querySelector<HTMLElement>(`[data-step="${key}"]`);
  if (!source || !caption) {
    console.error(`architecture demo: the page has no step "${key}"`);
    if (caption) caption.hidden = true;
    steps?.classList.remove("is-enhanced");
    return;
  }
  caption.replaceChildren(...Array.from(source.childNodes, (node) => node.cloneNode(true)));
  caption.hidden = false;
  steps?.classList.add("is-enhanced");
}

export function mountArchFaultMap(root: HTMLElement): void {
  const caption = root.querySelector<HTMLElement>("[data-iso-caption]");
  const steps = root.querySelector<HTMLElement>("[data-iso-steps]");
  const legacyPane = root.querySelector<HTMLElement>("[data-iso-legacy]");
  const legacyCode = root.querySelector<HTMLElement>("[data-iso-lcode]");
  const mingaCode = root.querySelector<HTMLElement>("[data-iso-mcode]");
  const queued = root.querySelector<HTMLElement>("[data-iso-queued]");
  const timer = root.querySelector<HTMLElement>("[data-iso-timer]");
  const buttons = Array.from(root.querySelectorAll<HTMLButtonElement>("[data-iso-fault]"));

  let state = createIsolationSimState();
  let shownView: IsolationView | null = null;
  let tickTimer: number | null = null;
  let typeTimer: number | null = null;

  function stopTimers(): void {
    if (tickTimer !== null) window.clearInterval(tickTimer);
    if (typeTimer !== null) window.clearInterval(typeTimer);
    tickTimer = null;
    typeTimer = null;
  }

  function render(): void {
    const reduced = prefersReducedMotion();

    if (state.view !== shownView) {
      shownView = state.view;
      showOnly(root, "data-iso-show", state.view);
      showStep(steps, caption, state.view);
      legacyPane?.classList.toggle("is-broken", state.view === "slow-during" || state.legacyDead);
      legacyPane?.classList.toggle("is-frozen", state.view === "slow-during");
    }

    if (legacyCode) renderElixirLineDom(legacyCode, state.legacyText);
    if (mingaCode) renderElixirLineDom(mingaCode, state.mingaText);
    if (queued) queued.textContent = String(state.legacyQueued);
    if (timer) {
      const counting = !reduced && state.view === "slow-during";
      timer.textContent = counting ? `${(state.remainingMs / 1000).toFixed(1)} s` : "";
    }

    for (const btn of buttons) {
      const kind = btn.getAttribute("data-iso-fault") as FaultKind;
      const label = faultButtonLabel(state, kind, reduced);
      btn.setAttribute("aria-pressed", state.fault === kind && state.remainingMs > 0 ? "true" : "false");
      for (const span of btn.querySelectorAll<HTMLElement>("[data-iso-label]")) {
        span.hidden = span.getAttribute("data-iso-label") !== label;
      }
    }
  }

  function start(kind: FaultKind): void {
    stopTimers();
    state = triggerIsolationFault(kind);

    if (prefersReducedMotion()) {
      state = applyTypedText(state, ISOLATION_TYPED);
      render();
      return;
    }

    render();
    let typed = 0;
    typeTimer = window.setInterval(() => {
      const ch = ISOLATION_TYPED[typed];
      if (ch === undefined) {
        if (typeTimer !== null) window.clearInterval(typeTimer);
        typeTimer = null;
        return;
      }
      typed += 1;
      state = applyTypedChar(state, ch);
      render();
    }, TYPE_INTERVAL_MS);
    tickTimer = window.setInterval(() => {
      state = tickIsolationSim(state, TICK_MS);
      if (state.remainingMs <= 0) stopTimers();
      render();
    }, TICK_MS);
  }

  root.addEventListener("click", (event) => {
    const btn = (event.target as HTMLElement | null)?.closest<HTMLElement>("[data-iso-fault]");
    if (!btn) return;
    const kind = btn.getAttribute("data-iso-fault");
    if (kind !== "slow_server" && kind !== "parser_crash") return;

    if (faultButtonLabel(state, kind, prefersReducedMotion()) === "next") {
      stopTimers();
      state = finishIsolationFault(state);
      render();
      return;
    }
    start(kind);
  });

  const controls = root.querySelector<HTMLElement>("[data-iso-controls]");
  if (controls) controls.hidden = false;
  render();
}

