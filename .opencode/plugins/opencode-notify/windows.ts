// Windows toast backend ported from opencode-notify 0.3.1 (src/notify/windows.ts).
// Behavior preserved: Powertoast actions Accept/Always/Reject/Dismiss,
// activation/dismiss resolution, mac sound-name mapping to Windows sounds.
export type NotifyActionResult = { action: string; activated: boolean };

export class WindowsNotifier {
  powertoast: any = null;

  async isAvailable(): Promise<boolean> {
    if (process.platform !== "win32") return false;
    try {
      this.powertoast = await import("powertoast");
      return true;
    } catch {
      return false;
    }
  }

  async notify(options: {
    title: string;
    message: string;
    actions?: string[];
    sound?: string;
  }): Promise<NotifyActionResult> {
    if (!this.powertoast) throw new Error("powertoast module not available");
    const { Toast } = this.powertoast;
    return new Promise<NotifyActionResult>((resolve) => {
      const toast = new Toast({
        title: options.title,
        message: options.message,
        duration: "long",
        appId: "com.opencode.notify",
        button: this.buildButtons(options.actions),
        audio:
          options.sound !== undefined
            ? { src: this.mapSoundToWindows(options.sound) }
            : undefined,
      });
      toast.on("activated", (event: any) => {
        const raw =
          typeof event === "string"
            ? event
            : (event?.arguments ?? event?.launch ?? "accept");
        resolve({
          action: this.normaliseAction(String(raw)),
          activated: true,
        });
      });
      toast.on("dismissed", (_reason: any) => {
        resolve({ action: "dismissed", activated: false });
      });
      toast.show({ keepalive: 120 }).catch(() => {
        resolve({ action: "dismissed", activated: false });
      });
    });
  }

  private buildButtons(actions?: string[]) {
    if (!actions || actions.length === 0) return undefined;
    return actions.map((label) => ({
      text: label,
      activation: { type: "foreground", launch: label.toLowerCase() },
    }));
  }

  private mapSoundToWindows(macSound: string): string {
    const soundMap: Record<string, string> = {
      Submarine: "ms-winsoundevent:Notification.Default",
      Glass: "ms-winsoundevent:Notification.IM",
      Basso: "ms-winsoundevent:Notification.Reminder",
      Ping: "ms-winsoundevent:Notification.Mail",
      Pop: "ms-winsoundevent:Notification.SMS",
    };
    return soundMap[macSound ?? ""] ?? "ms-winsoundevent:Notification.Default";
  }

  private normaliseAction(actionArg: string): string {
    const lowered = String(actionArg).toLowerCase();
    if (lowered === "accept") return "accept";
    if (lowered === "always") return "always";
    if (lowered === "reject") return "reject";
    return actionArg;
  }
}
