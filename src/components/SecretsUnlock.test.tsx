import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { expect, it, vi } from "vitest";
import SecretsUnlock from "./SecretsUnlock";

const unlock = vi.hoisted(() => vi.fn());
vi.mock("../api", () => ({ api: { secretsUnlock: unlock } }));
vi.mock("../i18n", () => ({ useI18n: () => ({ t: (label: string) => label }) }));

it("lets the user dismiss legacy recovery without submitting anything", () => {
  const close = vi.fn();
  render(<SecretsUnlock keyMissing={false} onClose={close} onUnlocked={vi.fn()} />);
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }));
  expect(close).toHaveBeenCalledOnce();
  expect(unlock).not.toHaveBeenCalled();
});

it("does not ask for a password when an automatic key is missing", () => {
  const close = vi.fn();
  render(<SecretsUnlock keyMissing onClose={close} onUnlocked={vi.fn()} />);
  expect(screen.queryByPlaceholderText("Master password")).toBeNull();
  fireEvent.click(screen.getByRole("button", { name: "Close" }));
  expect(close).toHaveBeenCalledOnce();
});

it("reloads credentials only after successful recovery", async () => {
  unlock.mockRejectedValueOnce(new Error("Incorrect password")).mockResolvedValueOnce(undefined);
  const recovered = vi.fn();
  render(<SecretsUnlock keyMissing={false} onClose={vi.fn()} onUnlocked={recovered} />);
  const input = screen.getByPlaceholderText("Master password");
  const submit = screen.getByRole("button", { name: "Unlock" });
  fireEvent.change(input, { target: { value: "wrong" } });
  fireEvent.click(submit);
  expect(await screen.findByText(/Incorrect password/)).toBeTruthy();
  expect(recovered).not.toHaveBeenCalled();
  fireEvent.change(input, { target: { value: "fixture" } });
  fireEvent.click(submit);
  await waitFor(() => expect(recovered).toHaveBeenCalledOnce());
});
