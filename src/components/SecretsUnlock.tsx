import { memo, useState } from "react";
import { Lock } from "lucide-react";
import { api } from "../api";
import { useI18n } from "../i18n";
import { Dialog } from "./ui/dialog";

type Props = {
  keyMissing: boolean;
  onClose: () => void;
  onUnlocked: () => void;
};

function SecretsUnlock({ onUnlocked, onClose, keyMissing }: Props) {
  const { t } = useI18n();
  const [password, setPassword] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function submit(e: React.FormEvent) {
    e.preventDefault();
    if (!password || busy) return;
    setBusy(true);
    setError(null);
    try {
      await api.secretsUnlock(password);
      setPassword("");
      onUnlocked();
    } catch (err) {
      setError(String(err));
    } finally {
      setBusy(false);
    }
  }

  return (
    <Dialog onClose={busy ? undefined : onClose}>
      {keyMissing ? (
        <div className="space-y-4">
          <p>{t("Restore access to the original system key or local key file, then reopen the app.")}</p>
          <button type="button" onClick={onClose}>{t("Close")}</button>
        </div>
      ) : (
        <form onSubmit={submit} className="space-y-4">
          <div className="flex items-center gap-2 text-base font-semibold">
            <Lock size={18} className="text-primary" />
            {t("Recover credentials")}
          </div>
          <p className="text-sm text-muted-foreground">
            {t("Enter the original master password once to recover saved credentials on this device.")}
          </p>
          <input
            type="password"
            autoFocus
            value={password}
            onChange={(e) => setPassword(e.target.value)}
            placeholder={t("Master password")}
            className="w-full rounded-md border border-input bg-background px-3 py-2 text-sm outline-none focus:ring-2 focus:ring-ring"
          />
          {error && <div className="text-sm text-destructive">{error}</div>}
          <button
            type="submit"
            disabled={!password || busy}
            className="inline-flex h-9 w-full items-center justify-center rounded-md bg-primary text-sm font-bold text-primary-foreground transition-colors hover:bg-primary/90 disabled:opacity-55"
          >
            {busy ? t("Unlocking…") : t("Unlock")}
          </button>
          <button type="button" disabled={busy} onClick={onClose}>{t("Cancel")}</button>
        </form>
      )}
    </Dialog>
  );
}

export default memo(SecretsUnlock);
