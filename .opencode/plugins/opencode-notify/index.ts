// Local OpenCode v2 port of opencode-notify 0.3.1.
// Behavior preserved from the V1 original (config file, quiet hours, terminal-focus
// suppression, actionable permission toasts, question/error/idle toasts, log file);
// APIs mapped to V2:
//   permission.ask hook       -> ctx.permission.hook("evaluate") setting event.effect
//   event permission.asked    -> ctx.event.subscribe -> ctx.permission.reply
//   event session.error       -> session.execution.failed / .interrupted
//   event session.idle        -> session.idle (unchanged name in V2)
//   tool.execute.before       -> ctx.tool.hook("execute.before")
//   client permission reply   -> ctx.permission.reply({ sessionID, requestID, decision })
// Windows focusTerminal is a no-op in the original (darwin/linux only) - preserved.
import { execSync } from "node:child_process";
import { appendFileSync, existsSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { WindowsNotifier } from "./windows.ts";

const DEFAULT_CONFIG: any = {
  sounds: {
    permission: "Submarine",
    error: "Basso",
  },
  quietHours: {
    enabled: false,
    start: "22:00",
    end: "08:00",
  },
  notifyChildSessions: false,
  terminal: null,
  focusAfterAction: true,
  notifyOnIdle: false,
  nativeMacNotifications: true,
};

function loadConfig(): any {
  const configPath = join(
    homedir(),
    ".config",
    "opencode",
    "opencode-notify.json",
  );
  if (!existsSync(configPath)) return { ...DEFAULT_CONFIG };
  try {
    const userConfig = JSON.parse(readFileSync(configPath, "utf-8"));
    return {
      ...DEFAULT_CONFIG,
      ...userConfig,
      sounds: { ...DEFAULT_CONFIG.sounds, ...(userConfig.sounds ?? {}) },
      quietHours: {
        ...DEFAULT_CONFIG.quietHours,
        ...(userConfig.quietHours ?? {}),
      },
    };
  } catch {
    console.warn("[opencode-notify] Failed to parse config, using defaults");
    return { ...DEFAULT_CONFIG };
  }
}

function parseTime(time: string) {
  const [hours, minutes] = time.split(":").map(Number);
  return { hours, minutes };
}

function isQuietHours(config: any): boolean {
  if (!config.quietHours?.enabled) return false;
  const now = new Date();
  const currentMinutes = now.getHours() * 60 + now.getMinutes();
  const start = parseTime(config.quietHours.start);
  const end = parseTime(config.quietHours.end);
  const startMinutes = start.hours * 60 + start.minutes;
  const endMinutes = end.hours * 60 + end.minutes;
  if (startMinutes > endMinutes) {
    return currentMinutes >= startMinutes || currentMinutes < endMinutes;
  }
  return currentMinutes >= startMinutes && currentMinutes < endMinutes;
}

function shouldSuppress(config: any, isChildSession: boolean): boolean {
  if (isQuietHours(config)) return true;
  if (isChildSession && !config.notifyChildSessions) return true;
  return false;
}

function detectTerminal(configuredTerminal: any): {
  app: string;
  processName?: string;
} {
  if (configuredTerminal) return { app: String(configuredTerminal) };
  if (process.env.WT_SESSION)
    return { app: "windows-terminal", processName: "WindowsTerminal" };
  const tp = process.env.TERM_PROGRAM?.toLowerCase();
  if (tp) return { app: tp };
  return { app: "unknown" };
}

function isWindowsAppFocused(processName?: string): boolean {
  if (!processName) return false;
  try {
    const script = [
      `Add-Type @"`,
      `using System;`,
      `using System.Runtime.InteropServices;`,
      `public class Win32 {`,
      `  [DllImport("user32.dll")]`,
      `  public static extern IntPtr GetForegroundWindow();`,
      `  [DllImport("user32.dll")]`,
      `  public static extern int GetWindowThreadProcessId(IntPtr hWnd, out int lpdwProcessId);`,
      `}`,
      `"@`,
      `$hwnd = [Win32]::GetForegroundWindow()`,
      `$pid = 0`,
      `[void][Win32]::GetWindowThreadProcessId($hwnd, [ref]$pid)`,
      `(Get-Process -Id $pid).ProcessName`,
    ].join("\n");
    const result = execSync(
      `powershell -Command "${script.replace(/"/g, '\\"')}"`,
      {
        encoding: "utf-8",
        timeout: 2000,
      },
    ).trim();
    return result.toLowerCase().includes(processName.toLowerCase());
  } catch {
    return false;
  }
}

function isTerminalFocused(terminal: { processName?: string }): boolean {
  if (process.platform === "win32")
    return isWindowsAppFocused(terminal.processName);
  return false;
}

// Faithful to the original: focusTerminal only implemented darwin/linux; windows is a no-op.
function focusTerminal(_terminal: {
  app: string;
  processName?: string;
}): void {}

class NotificationDispatcher {
  notifier: WindowsNotifier | null = null;
  initialised = false;
  config: any = null;

  async initialise(config: any): Promise<boolean> {
    if (this.initialised) return this.notifier !== null;
    this.initialised = true;
    this.config = config ?? null;
    if (process.platform === "win32") {
      const windows = new WindowsNotifier();
      if (await windows.isAvailable()) {
        this.notifier = windows;
        return true;
      }
    }
    console.warn(
      `[opencode-notify] No notification backend available for platform: ${process.platform}`,
    );
    return false;
  }

  async notify(options: {
    title: string;
    message: string;
    actions?: string[];
    sound?: string;
  }) {
    if (!this.notifier) {
      const available = await this.initialise(this.config);
      if (!available || !this.notifier)
        return { action: "dismissed", activated: false };
    }
    return this.notifier.notify(options);
  }

  async showPermissionRequest(tool: string, command: string, sound: string) {
    return this.notify({
      title: "Opencode Permission Request",
      message: command.length > 100 ? command.slice(0, 100) + "…" : command,
      sound,
      actions: ["Accept", "Always", "Reject", "Dismiss"],
    });
  }

  async showSessionComplete(message: string, sound: string) {
    await this.notify({ title: "Opencode", message, sound });
  }

  async showError(message: string, sound: string) {
    await this.notify({ title: "Opencode Error", message, sound });
  }

  async showQuestion(question: string, sound: string) {
    return this.notify({
      title: "Opencode Question",
      message: question,
      sound,
      actions: ["View", "Dismiss"],
    });
  }
}

const LOG_FILE = join(homedir(), ".opencode-notify.log");
function log(message: string) {
  try {
    appendFileSync(LOG_FILE, `${new Date().toISOString()} ${message}\n`);
  } catch {}
}
log("Module loaded (v2 local port)");

export default {
  id: "opencode-notify",
  async setup(ctx: any) {
    const config = loadConfig();
    const terminal = detectTerminal(config.terminal);
    const dispatcher = new NotificationDispatcher();
    const notifiedToolCalls = new Set<string>();
    const recentHandled = new Map<string, number>();
    let isShowingNotification = false;
    let hasNotifiedIdle = false;
    const available = await dispatcher.initialise(config);
    if (!available) log("No notification backend available for this platform.");
    log(`Initialised terminal=${terminal.app}`);

    const recentHandledMap = new Map<string, number>();
    const recentlyHandled = (key: string): boolean => {
      const t = recentHandledMap.get(key);
      return t !== undefined && Date.now() - t < 60_000;
    };
    const markHandled = (key: string) => {
      recentHandledMap.set(key, Date.now());
      for (const [k, t] of recentHandledMap) {
        if (Date.now() - t >= 60_000) recentHandledMap.delete(k);
      }
    };

    const handlePermissionToast = async (args: {
      dedupKey: string;
      permissionType: string;
      message: string;
    }): Promise<string> => {
      if (isShowingNotification) return "dismissed";
      isShowingNotification = true;
      markHandled(args.dedupKey);
      try {
        log(
          `Showing permission notification: ${args.permissionType} - ${args.message}`,
        );
        let timedOut = false;
        const result = await Promise.race([
          dispatcher.showPermissionRequest(
            args.permissionType,
            args.message,
            config.sounds.permission,
          ),
          new Promise<{ action: string; activated: boolean }>((resolve) =>
            setTimeout(() => {
              timedOut = true;
              resolve({ action: "dismissed", activated: false });
            }, 90_000),
          ),
        ]);
        if (timedOut)
          log(
            "Permission toast timed out after 90s; falling back to normal prompt",
          );
        log(
          `Permission result: action=${result.action}, activated=${result.activated}`,
        );
        const action = String(result.action).toLowerCase();
        if (
          result.activated &&
          config.focusAfterAction &&
          (action === "accept" || action === "always")
        ) {
          focusTerminal(terminal);
        }
        return action;
      } finally {
        isShowingNotification = false;
      }
    };

    // Primary actionable path: evaluate hook (blocks until toast answered, like V1 permission.ask)
    await ctx.permission.hook("evaluate", async (event: any) => {
      hasNotifiedIdle = false;
      const patterns = Array.isArray(event.resources)
        ? event.resources.join(", ")
        : String(event.resources ?? "");
      const dedupKey = `eval:${event.sessionID}:${event.action}:${patterns}`;
      log(`evaluate hook: action=${event.action}, resources=${patterns}`);
      if (shouldSuppress(config, false)) return;
      if (isTerminalFocused(terminal)) {
        log("Terminal is focused, skipping");
        return;
      }
      if (isShowingNotification || recentlyHandled(dedupKey)) return;
      const action = await handlePermissionToast({
        dedupKey,
        permissionType: String(event.action ?? "Permission"),
        message: patterns || "Permission requested",
      });
      if (action === "accept" || action === "always") {
        event.effect = "allow";
        if (action === "always") focusTerminal(terminal);
      } else if (action === "reject") {
        event.effect = "deny";
      }
    });

    // Question tool notifications (View/Dismiss only, as in the original)
    await ctx.tool.hook("execute.before", async (event: any) => {
      hasNotifiedIdle = false;
      const toolName = String(event.tool ?? "").toLowerCase();
      if (toolName !== "question" && toolName !== "askuserquestion") return;
      const callId = event.callID ?? event.id ?? `tool-${Date.now()}`;
      if (notifiedToolCalls.has(callId)) return;
      notifiedToolCalls.add(callId);
      if (shouldSuppress(config, false)) return;
      if (isTerminalFocused(terminal)) return;
      if (isShowingNotification) return;
      const args = event.input ?? {};
      const firstQuestion =
        args?.questions?.[0]?.question ??
        args?.question ??
        "Opencode has a question for you";
      log(
        `Showing question notification: ${String(firstQuestion).slice(0, 50)}...`,
      );
      isShowingNotification = true;
      try {
        const result = await dispatcher.showQuestion(
          String(firstQuestion),
          config.sounds.permission,
        );
        log(
          `Question result: action=${result.action}, activated=${result.activated}`,
        );
        if (
          result.activated &&
          config.focusAfterAction &&
          String(result.action).toLowerCase() !== "dismiss"
        ) {
          focusTerminal(terminal);
        }
      } finally {
        isShowingNotification = false;
      }
    });

    // Event stream: permission.asked fallback, idle completion, execution errors
    const controller = new AbortController();
    void (async () => {
      try {
        for await (const event of ctx.event.subscribe({
          types: [
            "permission.asked",
            "session.idle",
            "session.execution.failed",
            "session.execution.interrupted",
          ],
          signal: controller.signal,
        })) {
          const type: string = (event as any).type;
          const props: any = (event as any).properties ?? event;
          if (type === "permission.asked") {
            hasNotifiedIdle = false;
            const permissionType = props.permission ?? "Permission";
            const patterns = Array.isArray(props.patterns)
              ? props.patterns.join(", ")
              : String(props.patterns ?? "");
            const dedupKey = `ask:${props.sessionID}:${permissionType}:${patterns}`;
            const evalKey = `eval:${props.sessionID}:${permissionType}:${patterns}`;
            log(
              `permission.asked: id=${props.id}, permission=${permissionType}, patterns=${patterns}`,
            );
            if (shouldSuppress(config, false)) continue;
            if (isTerminalFocused(terminal)) continue;
            if (
              isShowingNotification ||
              recentlyHandled(dedupKey) ||
              recentlyHandled(evalKey)
            )
              continue;
            const action = await handlePermissionToast({
              dedupKey,
              permissionType: String(permissionType),
              message: patterns || "Permission requested",
            });
            let reply: string | null = null;
            if (action === "accept") reply = "once";
            else if (action === "always") reply = "always";
            else if (action === "reject") reply = "reject";
            if (reply && props.id && props.sessionID) {
              try {
                await ctx.permission.reply({
                  sessionID: props.sessionID,
                  requestID: props.id,
                  decision: reply,
                });
                log(`Permission reply sent: ${reply} for ${props.id}`);
              } catch (e: any) {
                log(`Error sending permission reply: ${e?.message ?? e}`);
              }
            }
            continue;
          }
          if (type === "session.idle") {
            if (!config.notifyOnIdle || hasNotifiedIdle) continue;
            if (shouldSuppress(config, false)) continue;
            if (isTerminalFocused(terminal)) continue;
            hasNotifiedIdle = true;
            await dispatcher.showSessionComplete(
              "Agent has stopped and is waiting for input",
              config.sounds.permission,
            );
            continue;
          }
          if (
            type === "session.execution.failed" ||
            type === "session.execution.interrupted"
          ) {
            if (shouldSuppress(config, false)) continue;
            if (isTerminalFocused(terminal)) continue;
            const message =
              props.error?.data?.message ??
              props.error?.message ??
              props.message ??
              "An error occurred";
            await dispatcher.showError(String(message), config.sounds.error);
            continue;
          }
        }
      } catch (e: any) {
        if (!controller.signal.aborted)
          log(`event stream error: ${e?.message ?? e}`);
      }
    })();

    return () => controller.abort();
  },
};
