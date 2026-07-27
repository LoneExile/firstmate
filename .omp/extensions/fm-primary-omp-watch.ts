// Firstmate primary watcher bridge for OMP (Oh My Pi).
//
// The .omp/extensions/ twin of .pi/extensions/fm-primary-pi-watch.ts (kept in
// lockstep with the Pi watcher). OMP is a Pi fork with a Pi-compatible extension
// API; the OMP adaptations are the import specifier, the marker filename, "OMP"
// wording, a `pi.zod` (not typebox) tool schema, a typed ChildProcess (this
// repo's TS lint disallows `any`), `Promise.withResolvers` (per this repo's TS
// lint), and the `FM_OMP_ARM_READY_TIMEOUT_MS` knob. OMP auto-loads
// `.omp/extensions/`, never `.pi/`.
//
// Watcher continuity is extension-owned (port of upstream #693): the watcher
// stays intentionally one-shot (one actionable reason closes one cycle), and
// this adapter re-arms across the process boundary instead of depending on the
// model remembering a re-arm step. After an actionable child close it starts and
// verifies ONE singleton successor arm BEFORE it delivers the wake (Option B: the
// fleet is protected before the model handles the wake whenever restoration
// succeeds), with bounded exponential retry and a typed continuity-restoration
// failure so the model is never left blind when restoration fails. It reads the
// arm layer's existing `watcher: started|attached` readiness lines, so the
// safety-critical bin/fm-watch-arm.sh loop is untouched.
//
// Away-mode ownership (AGENTS.md section 8): while state/.afk exists the
// sub-supervisor daemon owns the sole watcher and needs the watch singleton
// lock. This extension must not arm or re-arm during that window, and it must
// drop any live arm child as soon as .afk appears so the daemon is not stuck
// on a "already running" no-op. Leaving afk restores automatic arming. The
// OpenCode twin gates new arms the same way via shouldArm.
import { type ChildProcess, spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";

type ArmResult = {
  ok: boolean;
  message: string;
  // Set when startArm refused because state/.afk is present. Structured so
  // restore/retry paths do not depend on message wording.
  quiesced?: boolean;
};

type LockOwnership = "owned" | "missing" | "other";

type CloseClassification = {
  kind: "actionable" | "failure";
  message: string;
};

const extensionFile = fileURLToPath(import.meta.url);
const extensionDir = dirname(extensionFile);
const root = resolve(extensionDir, "../..");
const fmHome = process.env.FM_HOME || process.env.FM_ROOT_OVERRIDE || root;
const fmRoot = process.env.FM_ROOT_OVERRIDE || root;
const state = process.env.FM_STATE_OVERRIDE || `${fmHome}/state`;
const config = process.env.FM_CONFIG_OVERRIDE || `${fmHome}/config`;
const armScript = `${fmRoot}/bin/fm-watch-arm.sh`;
const marker = `${state}/.omp-watch-extension-loaded`;
// R2a banner idempotency: a "look now" poke is pending until fm-wake-drain.sh
// runs; the deduped durable queue is the truth the captain actually drains.
const bannerPendingMarker = `${state}/.wake-banner-pending`;
const wakeQueue = `${state}/.wake-queue`;
// Durable away-mode flag owned by /afk; presence means the daemon owns the watcher.
const afkFlag = `${state}/.afk`;
const extensionVersion = `sha256:${createHash("sha256").update(readFileSync(extensionFile)).digest("hex")}`;
const retryBaseMs = positiveInteger("FM_WATCH_REARM_RETRY_BASE_MS", 250);
const retryMaxMs = positiveInteger("FM_WATCH_REARM_RETRY_MAX_MS", 4000);
const retryLimit = positiveInteger("FM_WATCH_REARM_RETRY_LIMIT", 5);
const armReadyTimeoutMs = positiveInteger("FM_OMP_ARM_READY_TIMEOUT_MS", 12000);
const armRetireTimeoutMs = positiveInteger("FM_WATCH_ARM_RETIRE_TIMEOUT_MS", 1000);
// How often to notice enter/leave of state/.afk while an arm child is live.
const afkPollMs = positiveInteger("FM_WATCH_AFK_POLL_MS", 500);

let child: ChildProcess | null = null;
let retryTimer: NodeJS.Timeout | null = null;
let retryFailures = 0;
let stopping = false;
let seq = 0;
let restoring = false;
const armReadiness = new WeakMap<ChildProcess, Promise<boolean>>();
const armClose = new WeakMap<ChildProcess, Promise<void>>();
// The arm layer prints this once it has confirmed a live watcher (a fresh child
// or an attached successor); it is the readiness signal continuity waits on.
const armEstablishedPattern = /^watcher: (?:started|attached)\b/m;

function positiveInteger(name: string, fallback: number): number {
  const value = Number(process.env[name]);
  if (!Number.isFinite(value) || value <= 0) return fallback;
  return Math.floor(value);
}

function parentPid(pid: string): string {
  const result = spawnSync("ps", ["-o", "ppid=", "-p", pid], { encoding: "utf8" });
  if (result.status !== 0) return "";
  return result.stdout.trim();
}

function pidAlive(pid: string): boolean {
  try {
    process.kill(Number(pid), 0);
    return true;
  } catch {
    return false;
  }
}

function lockOwnership(): LockOwnership {
  let lockPid = "";
  try {
    lockPid = readFileSync(`${state}/.lock`, "utf8").trim();
  } catch {
    return "missing";
  }
  if (!/^[0-9]+$/.test(lockPid) || lockPid === "1") return "other";
  let pid = String(process.pid);
  for (let i = 0; i < 8; i += 1) {
    if (pid === lockPid) return "owned";
    pid = parentPid(pid);
    if (!pid || pid === "1") break;
  }
  return pidAlive(lockPid) ? "other" : "missing";
}

function afkPresent(): boolean {
  return existsSync(afkFlag);
}

function markLoaded(): void {
  if (lockOwnership() === "other") return;
  mkdirSync(state, { recursive: true });
  writeFileSync(marker, `${extensionVersion}\n${process.pid}\n`);
}

function actionableLine(output: string): string {
  const lines = output.split(/\r?\n/);
  return lines.find((line) => /^(signal:|stale:|check:|heartbeat($|:))/.test(line)) || "";
}

function classifyClose(stdout: string, stderr: string, code: number | null, signal: NodeJS.Signals | null): CloseClassification {
  const combined = `${stdout}\n${stderr}`.trim();
  const reason = actionableLine(combined);
  if (reason) return { kind: "actionable", message: reason };
  const healthy = combined.split(/\r?\n/).find((line) => /^watcher: healthy\b/.test(line));
  if (healthy) {
    return {
      kind: "failure",
      message: `watcher: FAILED - OMP extension arm child found an external healthy watcher instead of owning wake delivery\n${healthy}`,
    };
  }
  const failed = combined.split(/\r?\n/).find((line) => /^watcher: FAILED/.test(line));
  if (failed) return { kind: "failure", message: failed };
  if (signal) {
    return {
      kind: "failure",
      message: `watcher: FAILED - OMP extension arm child ended from ${signal}${combined ? `\n${combined}` : ""}`,
    };
  }
  if (code && code !== 0) {
    return {
      kind: "failure",
      message: `watcher: FAILED - fm-watch-arm.sh exited ${code}${combined ? `\n${combined}` : ""}`,
    };
  }
  return {
    kind: "failure",
    message: "watcher: FAILED - OMP extension arm cycle ended without an actionable reason",
  };
}

export default function (pi: ExtensionAPI) {
  let afkPollTimer: NodeJS.Timeout | null = null;
  let lastAfkPresent = afkPresent();

  // Quiet-stop: kill the live arm and cancel retries WITHOUT flipping `stopping`,
  // so leaving afk can re-arm later. Full stop still sets stopping=true.
  function releaseArmChild(): void {
    clearTimeout(retryTimer ?? undefined);
    retryTimer = null;
    retryFailures = 0;
    restoring = false;
    if (child) child.kill("SIGTERM");
    child = null;
  }

  function stopArm(): void {
    stopping = true;
    if (afkPollTimer) {
      clearInterval(afkPollTimer);
      afkPollTimer = null;
    }
    releaseArmChild();
  }

  // Away mode takes the watch singleton: drop any extension-owned arm so the
  // daemon's fm-watch.sh is not stuck on "already running".
  function quiesceForAfk(): void {
    if (stopping) return;
    releaseArmChild();
  }

  function resumeAfterAfk(): void {
    if (stopping) return;
    if (afkPresent()) return;
    if (lockOwnership() !== "owned") return;
    startArm();
  }

  function pollAfkFlag(): void {
    if (stopping) return;
    const present = afkPresent();
    if (present === lastAfkPresent) return;
    lastAfkPresent = present;
    if (present) {
      quiesceForAfk();
      return;
    }
    resumeAfterAfk();
  }

  afkPollTimer = setInterval(pollAfkFlag, afkPollMs);
  afkPollTimer.unref();
  // Session may load already in away mode; stay quiet from the first tick.
  if (lastAfkPresent) quiesceForAfk();

  const cleanupOnProcessExit = () => {
    stopArm();
  };
  process.once("exit", cleanupOnProcessExit);

  async function sendWake(message: string): Promise<void> {
    await pi.sendUserMessage(
      `FIRSTMATE WATCHER WAKE: ${message}\n\nRun bin/fm-wake-drain.sh first and handle the queued wake, then resume OMP supervision. Watcher continuity is extension-owned; no manual re-arm is needed.`,
      { deliverAs: "followUp" },
    );
  }

  async function deliverRoutineWake(message: string): Promise<void> {
    // R2a queue-truth banner idempotency: the deduped durable queue
    // (state/.wake-queue) is the authoritative list the captain drains; this
    // banner is only a "look now" poke. Skip a redundant poke while a prior
    // banner is still pending (marker) AND the queue still has undrained items,
    // so N watcher cycles do not pile N FIRSTMATE WATCHER WAKE follow-ups behind
    // a busy/blocked captain. Fail OPEN: an empty queue or no pending marker
    // always pokes, so the last wake is never dropped. fm-wake-drain.sh clears
    // the marker, re-opening the poke on the next wake.
    try {
      if (existsSync(bannerPendingMarker) && statSync(wakeQueue).size > 0) return;
    } catch {
      // Any stat/exists error -> fall through and send; never drop a poke.
    }
    try {
      writeFileSync(bannerPendingMarker, "");
    } catch {
      // Best-effort marker; a write failure just means the next cycle also pokes.
    }
    await sendWake(message);
  }

  function surfaceFailure(message: string): void {
    void sendWake(message).catch(() => {
      // OMP owns delivery errors; continuity restoration never waits on prompting.
    });
  }

  function retryDelay(attempt: number): number {
    return Math.min(retryMaxMs, retryBaseMs * 2 ** Math.max(0, attempt - 1));
  }

  function waitForRetry(attempt: number): Promise<void> {
    const { promise, resolve } = Promise.withResolvers<void>();
    const timer = setTimeout(() => resolve(), retryDelay(attempt));
    timer.unref();
    return promise;
  }

  function waitForReadiness(armChild: ChildProcess): Promise<boolean> {
    const readiness = armReadiness.get(armChild);
    if (!readiness) return Promise.resolve(false);
    const { promise, resolve } = Promise.withResolvers<boolean>();
    const timer = setTimeout(() => resolve(false), armReadyTimeoutMs);
    timer.unref();
    void readiness.then((ready) => {
      clearTimeout(timer);
      resolve(ready);
    });
    return promise;
  }

  async function retireArm(armChild: ChildProcess | null): Promise<boolean> {
    if (!armChild) return true;
    armChild.kill("SIGTERM");
    const closed = armClose.get(armChild);
    if (!closed) return false;
    const { promise, resolve } = Promise.withResolvers<boolean>();
    const timer = setTimeout(() => resolve(false), armRetireTimeoutMs);
    timer.unref();
    void closed.then(() => {
      clearTimeout(timer);
      resolve(true);
    });
    return promise;
  }

  async function restoreAfterActionableClose(predecessorArmPid: string): Promise<string> {
    let failure = "";
    for (let attempt = 0; attempt <= retryLimit; attempt += 1) {
      if (stopping) return "";
      // Away mode may land between the actionable close and this restore; the
      // daemon owns the watcher then, so skip successor restoration quietly.
      if (afkPresent()) return "";
      const replacement = startArm(predecessorArmPid);
      const successorChild = child;
      // startArm reports ok+quiesced with no child while .afk is set.
      if (replacement.quiesced) return "";
      if (replacement.ok && successorChild && (await waitForReadiness(successorChild))) return "";
      if (replacement.ok) {
        failure = "watcher: FAILED - OMP extension could not verify a ready successor watcher";
        if (!(await retireArm(successorChild))) {
          return `${failure}\nwatcher: FAILED - OMP extension could not restore watcher continuity because the unready successor arm did not exit within ${armRetireTimeoutMs}ms`;
        }
      } else {
        failure = /(?:read-only|no live session)/.test(replacement.message)
          ? `watcher: FAILED - OMP extension cannot restore continuity because this session no longer owns the lock\n${replacement.message}`
          : `watcher: FAILED - OMP extension could not start the successor watcher cycle\n${replacement.message}`;
        if (/(?:read-only|no live session)/.test(replacement.message)) break;
      }
      if (attempt === retryLimit) break;
      await waitForRetry(attempt + 1);
    }
    return `${failure}\nwatcher: FAILED - OMP extension could not restore watcher continuity after ${retryLimit} retries`;
  }

  function scheduleRetry(message: string, predecessorArmPid: string): void {
    if (stopping || child || retryTimer) return;
    if (afkPresent()) return;
    const ownership = lockOwnership();
    if (ownership !== "owned") {
      surfaceFailure(`watcher: FAILED - OMP extension cannot restore continuity because this session no longer owns the lock\n${message}`);
      return;
    }
    retryFailures += 1;
    if (retryFailures > retryLimit) {
      surfaceFailure(`watcher: FAILED - OMP extension could not restore watcher continuity after ${retryLimit} retries\n${message}`);
      return;
    }
    const timer = setTimeout(() => {
      if (retryTimer === timer) retryTimer = null;
      const result = startArm(predecessorArmPid);
      if (!result.ok) {
        surfaceFailure(`watcher: FAILED - OMP extension could not launch a continuity retry\n${result.message}`);
      }
    }, retryDelay(retryFailures));
    timer.unref();
    retryTimer = timer;
  }

  function startArm(predecessorArmPid = ""): ArmResult {
    if (stopping) return { ok: false, message: "watcher: not armed - OMP session is shutting down" };
    // Away mode: daemon owns the sole watcher (AGENTS.md section 8). Refuse to
    // arm or re-arm so we never hold the watch singleton lock out from under it.
    if (afkPresent()) {
      releaseArmChild();
      return {
        ok: true,
        quiesced: true,
        message: "watcher: quiesced - away mode is active; the sub-supervisor daemon owns the watcher",
      };
    }
    const ownership = lockOwnership();
    if (ownership === "other") return { ok: false, message: "watcher: read-only - session lock is held by another firstmate session" };
    if (ownership === "missing") {
      return {
        ok: false,
        message: "watcher: not armed - no live session holds the lock; run bin/fm-session-start.sh to reclaim it, then call fm_watch_arm_omp to re-arm",
      };
    }
    markLoaded();
    if (child) return { ok: true, message: "watcher: healthy - OMP extension already has an arm child" };
    if (retryTimer) return { ok: true, message: "watcher: continuity retry already scheduled by the OMP extension" };
    const id = ++seq;
    const env = {
      ...process.env,
      FM_HOME: fmHome,
      FM_ROOT_OVERRIDE: fmRoot,
      FM_CONFIG_OVERRIDE: config,
      FM_WATCH_ARM_SCRIPT: armScript,
      FM_WATCH_PREDECESSOR_ARM_PID: predecessorArmPid,
    };
    const armChild = spawn("bash", ["-lc", "config_dir=\"${FM_CONFIG_OVERRIDE:-$FM_HOME/config}\"; [ -f \"$config_dir/x-mode.env\" ] && . \"$config_dir/x-mode.env\"; exec \"$FM_WATCH_ARM_SCRIPT\" --restart"], {
      cwd: fmRoot,
      env,
      stdio: ["ignore", "pipe", "pipe"],
    });
    child = armChild;
    let stdout = "";
    let stderr = "";
    let settled = false;
    let readinessSettled = false;
    const { promise: readiness, resolve: resolveReadiness } = Promise.withResolvers<boolean>();
    armReadiness.set(armChild, readiness);
    const { promise: closed, resolve: resolveClosed } = Promise.withResolvers<void>();
    armClose.set(armChild, closed);
    const settleReadiness = (ready: boolean): void => {
      if (readinessSettled) return;
      readinessSettled = true;
      resolveReadiness(ready);
    };
    armChild.stdout?.on("data", (chunk: Buffer) => {
      stdout += chunk.toString();
      if (armEstablishedPattern.test(`${stdout}\n${stderr}`)) settleReadiness(true);
    });
    armChild.stderr?.on("data", (chunk: Buffer) => {
      stderr += chunk.toString();
      if (armEstablishedPattern.test(`${stdout}\n${stderr}`)) settleReadiness(true);
    });
    armChild.on("close", (code: number | null, signal: NodeJS.Signals | null) => {
      if (settled) return;
      settled = true;
      resolveClosed();
      settleReadiness(false);
      if (child === armChild) child = null;
      if (stopping) return;
      // Mid-cycle afk enter (or our own quiesce TERM) must not re-arm or poke the
      // primary; the daemon owns triage for the rest of the away stretch.
      if (afkPresent()) return;
      const classification = classifyClose(stdout, stderr, code, signal);
      const predecessor = String(armChild.pid ?? "");
      if (classification.kind === "actionable") {
        retryFailures = 0;
        restoring = true;
        void (async () => {
          const failure = await restoreAfterActionableClose(predecessor);
          restoring = false;
          if (stopping) return;
          if (failure) {
            // A continuity-restoration failure is an alarm, never a routine poke:
            // deliver it unconditionally so idempotency can never swallow it.
            await sendWake(`${classification.message}\n\n${failure}`);
          } else {
            await deliverRoutineWake(classification.message);
          }
        })().catch(() => {
          // OMP owns delivery errors; fail open so the extension never wedges the session.
        });
        return;
      }
      if (restoring) return;
      scheduleRetry(classification.message, predecessor);
    });
    armChild.on("error", (error: Error) => {
      if (settled) return;
      settled = true;
      resolveClosed();
      settleReadiness(false);
      if (child === armChild) child = null;
      if (stopping) return;
      if (restoring) return;
      scheduleRetry(`watcher: FAILED - OMP extension arm child ${id} failed: ${error.message}`, String(armChild.pid ?? ""));
    });
    return { ok: true, message: `watcher: started OMP extension arm child ${id}` };
  }

  pi.on?.("session_start", () => {
    markLoaded();
    lastAfkPresent = afkPresent();
    if (lastAfkPresent) quiesceForAfk();
  });
  pi.on?.("session_shutdown", () => {
    stopArm();
    process.off("exit", cleanupOnProcessExit);
  });

  pi.registerCommand?.("fm-watch-arm-omp", {
    description: "Arm firstmate watcher supervision through the OMP extension instead of foreground bash.",
    handler: async (_args, ctx) => {
      const result = startArm();
      ctx.ui.notify(result.message, result.ok ? "info" : "warning");
    },
  });

  // The command above is the primary arm path. The tool mirrors it for tool-driven
  // arming. OMP's ToolDefinition has no promptSnippet/promptGuidelines fields
  // (Pi 0.80.5-only), so they are omitted, and the schema uses pi.zod (OMP-canonical)
  // rather than Pi's typebox Type.Object({}). Guarded so an OMP-specific schema or
  // registration difference can never break the watcher extension load.
  try {
    pi.registerTool?.({
      name: "fm_watch_arm_omp",
      label: "Arm firstmate watcher",
      description: "Arm OMP watcher supervision. Always use this tool instead of running bin/fm-watch-arm.sh through bash.",
      parameters: pi.zod.object({}),
      execute: async () => {
        const result = startArm();
        return {
          content: [{ type: "text", text: result.message }],
          details: result,
        };
      },
    });
  } catch {
    // Optional tool; the /fm-watch-arm-omp command remains available.
  }

  markLoaded();
}
