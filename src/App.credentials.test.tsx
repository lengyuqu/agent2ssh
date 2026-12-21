import { fireEvent, render, screen } from "@testing-library/react";
import { expect, it, vi } from "vitest";
import App from "./App";
import { I18nProvider } from "./i18n";
import { ThemeProvider } from "./theme";
import { ToastProvider } from "./components/ui/toast";

const unlock = vi.hoisted(() => vi.fn());
vi.mock("./api", () => ({
  api: {
    setTrayLabels: async () => undefined,
    listHosts: async () => [{ name: "demo", host: "127.0.0.1", group: "default" }],
    listHostGroups: async () => [],
    listProxies: async () => [],
    fetchApprovals: async () => [],
    connectionStatus: async () => [],
    listAudit: async () => [],
    getWebDavSyncConfig: async () => ({ enabled: false }),
    getGateStatus: async () => ({ mode: "active" }),
    getDaemonHealth: async () => ({ ok: true }),
    secretsStatus: async () => ({ initialized: true, unlocked: false }),
    secretsUnlock: unlock,
  },
  reportError: vi.fn(),
  getDaemonUrl: () => "",
}));
vi.mock("./eventsBus", () => ({ useAgentEvents: () => {}, useEventsStatus: () => "live" }));

it("opens the dashboard with a locked legacy store and only asks for recovery on request", async () => {
  localStorage.setItem("agent2ssh.language", "en");
  render(<ThemeProvider><I18nProvider><ToastProvider><App /></ToastProvider></I18nProvider></ThemeProvider>);
  const recover = await screen.findByRole("button", { name: "Recover credentials" });
  expect(screen.queryByPlaceholderText("Master password")).toBeNull();
  fireEvent.click(recover);
  expect(screen.getByPlaceholderText("Master password")).toBeTruthy();
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }));
  expect(screen.queryByPlaceholderText("Master password")).toBeNull();
  expect(unlock).not.toHaveBeenCalled();
});
