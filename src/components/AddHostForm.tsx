import { FileKey, Plus, X } from "lucide-react";
import { memo, FormEvent, useEffect, useState  } from "react";
import { api, reportError } from "../api";
import { useI18n } from "../i18n";
import { labelCls } from "../lib/ui-classes";
import type { HostGroup, HostProfile, ProxyProfile, SshKeyInfo } from "../types";
import HostSelector from "./HostSelector";
import { Button } from "./ui/button";
import { Card } from "./ui/card";
import { IconButton } from "./ui/icon-button";
import { Input } from "./ui/input";
import { Select } from "./ui/select";
import { useToast } from "./ui/toast";

const emptyForm = {
  name: "",
  host: "",
  user: "",
  port: 22,
  auth_mode: "password" as "password" | "managed_key" | "manual_key",
  key_path: "",
  password: "",
  passphrase: "",
  clear_passphrase: false,
  jump_host: "",
  proxy_id: "",
  tags: "",
  group: "default",
  env: "",
  role: "",
  owner: "",
  ai_allowed: true,
};

type Props = {
  hosts: HostProfile[];
  groups: HostGroup[];
  proxies: ProxyProfile[];
  initialGroup: string;
  editingHost?: HostProfile | null;
  onCancelEdit?: () => void;
  onSaved: (name: string) => void | Promise<void>;
  /** Open the Netcatty importer. Shown only while adding, once a host exists. */
  onImportNetcatty?: () => void;
};

function formFromHost(host: HostProfile) {
  const auth_mode = host.key_path ? "manual_key" : "password";
  return {
    name: host.name,
    host: host.host,
    user: host.user ?? "",
    port: host.port ?? 22,
    auth_mode: auth_mode as "password" | "managed_key" | "manual_key",
    key_path: host.key_path ?? "",
    password: "",
    passphrase: "",
    clear_passphrase: false,
    jump_host: host.jump_host ?? "",
    proxy_id: host.proxy_id ?? "",
    tags: (host.tags ?? []).join(", "),
    group: host.group || "default",
    env: host.env ?? "",
    role: host.role ?? "",
    owner: host.owner ?? "",
    ai_allowed: host.ai_allowed ?? true,
  };
}

function AddHostForm({
  hosts,
  groups,
  proxies,
  initialGroup,
  editingHost,
  onCancelEdit,
  onSaved,
  onImportNetcatty,
}: Props) {
  const { t } = useI18n();
  const { showToast } = useToast();
  const [form, setForm] = useState(emptyForm);
  const [keys, setKeys] = useState<SshKeyInfo[]>([]);
  const [saving, setSaving] = useState(false);
  const isEditing = Boolean(editingHost);

  useEffect(() => {
    api.listKeys().then(setKeys).catch(() => setKeys([]));
  }, []);

  useEffect(() => {
    setForm(editingHost ? formFromHost(editingHost) : { ...emptyForm, group: initialGroup || "default" });
  }, [editingHost, initialGroup]);

  async function handleSubmit(event: FormEvent) {
    event.preventDefault();
    if (form.proxy_id && !proxies.some((proxy) => proxy.id === form.proxy_id)) {
      showToast("error", t("The selected proxy no longer exists. Choose another proxy or a direct connection."));
      return;
    }
    const keyPath = form.key_path.trim();
    if (form.auth_mode !== "password" && !keyPath) {
      showToast("error", t("Select or enter an SSH key before saving this host."));
      return;
    }
    const tags = form.tags
      .split(",")
      .map((t) => t.trim())
      .filter(Boolean);
    const switchedToKey =
      editingHost && !editingHost.key_path && form.auth_mode !== "password";
    const hostPayload: HostProfile = {
      name: form.name.trim(),
      host: form.host.trim(),
      user: form.user.trim() || null,
      port: form.port || null,
      key_path: form.auth_mode === "password" ? null : keyPath,
      password: switchedToKey ? "" : form.password || null,
      passphrase:
        form.auth_mode === "password"
          ? editingHost
            ? ""
            : null
          : form.clear_passphrase
            ? ""
            : form.passphrase || null,
      jump_host: form.jump_host.trim() || null,
      proxy_id: form.proxy_id.trim() || null,
      tags,
      group: form.group || "default",
      env: form.env.trim() || null,
      role: form.role.trim() || null,
      owner: form.owner.trim() || null,
      ai_allowed: form.ai_allowed,
      // Not editable here, but it must survive the round trip: `update_host`
      // replaces the stored profile wholesale and only preserves `password`
      // and `passphrase` when they are omitted (`core.rs:200-216`). Dropping
      // this field silently turns off a `host add --init-command` that was
      // working, with nothing in the UI to show it ever existed.
      init_command: editingHost?.init_command ?? null,
    };
    setSaving(true);
    try {
      if (editingHost) {
        await api.updateHost(editingHost.name, hostPayload);
      } else {
        await api.addHost(hostPayload);
      }
      await onSaved(hostPayload.name);
      setForm(emptyForm);
      onCancelEdit?.();
    } catch (err) {
      showToast("error", t("Failed to save host: {error}", { error: String(err) }));
      reportError("add-host-form", "save host failed", err, {
        name: hostPayload.name,
        editing: Boolean(editingHost),
      });
    } finally {
      setSaving(false);
    }
  }

  const otherHosts = hosts.filter((h) => h.name !== (editingHost?.name ?? form.name));

  return (
    <Card className="space-y-4 p-4">
      <div className="flex items-center gap-2 font-semibold">
        <Plus size={16} className="text-muted-foreground" />
        {isEditing ? t("Edit Host") : t("Add Host")}
        {!isEditing && hosts.length > 0 && onImportNetcatty && (
          <Button
            type="button"
            variant="secondary"
            size="sm"
            className="ml-auto"
            onClick={onImportNetcatty}
          >
            {t("Import from Netcatty")}
          </Button>
        )}
        {isEditing && (
          <IconButton className="ml-auto" type="button" title={t("Cancel")} onClick={onCancelEdit}>
            <X size={14} />
          </IconButton>
        )}
      </div>
      <form className="grid gap-3.5" onSubmit={handleSubmit}>
        <label className={labelCls}>
          {t("Alias")}
          <Input
            required
            value={form.name}
            onChange={(e) => setForm({ ...form, name: e.target.value })}
            placeholder="prod"
          />
        </label>
        <label className={labelCls}>
          {t("Host")}
          <Input
            required
            value={form.host}
            onChange={(e) => setForm({ ...form, host: e.target.value })}
            placeholder="10.0.0.12"
          />
        </label>
        <div className="grid grid-cols-[1fr_110px] gap-2.5">
          <label className={labelCls}>
            {t("User")}
            <Input
              value={form.user}
              onChange={(e) => setForm({ ...form, user: e.target.value })}
              placeholder="ubuntu"
            />
          </label>
          <label className={labelCls}>
            {t("Port")}
            <Input
              type="number"
              min={1}
              max={65535}
              value={form.port}
              onChange={(e) => setForm({ ...form, port: Number(e.target.value) })}
            />
          </label>
        </div>
        <label className={labelCls}>
          {t("Authentication")}
          <Select
            value={form.auth_mode}
            onChange={(e) =>
              setForm({
                ...form,
                auth_mode: e.target.value as typeof form.auth_mode,
                key_path: "",
                password: "",
                passphrase: "",
                clear_passphrase: false,
              })
            }
          >
            <option value="password">{t("Password")}</option>
            <option value="managed_key">{t("Managed key")}</option>
            <option value="manual_key">{t("Manual key path")}</option>
          </Select>
        </label>

        {form.auth_mode === "managed_key" && (
          <label className={labelCls}>
            {t("SSH Key")}
            <Select
              value={form.key_path}
              onChange={(e) => setForm({ ...form, key_path: e.target.value })}
            >
              <option value="">{t("Select a key")}</option>
              {keys.map((k) => (
                <option key={k.name} value={k.private_path}>
                  {k.name} ({k.key_type})
                </option>
              ))}
            </Select>
          </label>
        )}

        {form.auth_mode === "manual_key" && (
          <label className={labelCls}>
            {t("Manual key path")}
            <Input
              value={form.key_path}
              onChange={(e) => setForm({ ...form, key_path: e.target.value })}
              placeholder="~/.ssh/id_ed25519"
            />
          </label>
        )}

        {form.auth_mode !== "password" && (
          <label className={labelCls}>
            {t("Private key passphrase")}
            <Input
              type="password"
              value={form.passphrase}
              onChange={(e) =>
                setForm({ ...form, passphrase: e.target.value, clear_passphrase: false })
              }
              placeholder={t("Optional")}
              disabled={form.clear_passphrase}
            />
            {isEditing && (
              <span className="flex items-center gap-2 text-xs font-normal text-muted-foreground">
                <input
                  type="checkbox"
                  checked={form.clear_passphrase}
                  onChange={(event) =>
                    setForm({
                      ...form,
                      clear_passphrase: event.target.checked,
                      passphrase: "",
                    })
                  }
                />
                {t("Clear saved passphrase")}
              </span>
            )}
            <span className="text-xs font-normal leading-snug text-muted-foreground">
              {t("Saved automatically in the encrypted credential store.")}
            </span>
          </label>
        )}

        {form.auth_mode === "password" && (
          <label className={labelCls}>
            {t("SSH Password")}
            <Input
              type="password"
              value={form.password}
              onChange={(e) => setForm({ ...form, password: e.target.value })}
              placeholder={t("Password")}
            />
            <span className="text-xs font-normal leading-snug text-muted-foreground">
              {t("Password is stored locally in the Agent2SSH config. Exec, ping, SFTP, jump hosts, sessions, terminals, and tunnels use the embedded SSH backend; system ssh/scp/sshpass are not required for SSH transport.")}
            </span>
          </label>
        )}
        <label className={labelCls}>
          {t("Group")}
          <Select
            value={form.group}
            onChange={(e) => setForm({ ...form, group: e.target.value })}
          >
            {groups.map((group) => (
              <option key={group.id} value={group.id}>
                {group.name}
              </option>
            ))}
          </Select>
        </label>
        <label className={labelCls}>
          {t("Tags (comma-separated)")}
          <Input
            value={form.tags}
            onChange={(e) => setForm({ ...form, tags: e.target.value })}
            placeholder="production, web, staging"
          />
        </label>
        <div className="grid grid-cols-3 gap-2.5">
          <label className={labelCls}>
            {t("Env")}
            <Input
              value={form.env}
              onChange={(e) => setForm({ ...form, env: e.target.value })}
              placeholder="prod"
            />
          </label>
          <label className={labelCls}>
            {t("Role")}
            <Input
              value={form.role}
              onChange={(e) => setForm({ ...form, role: e.target.value })}
              placeholder="web"
            />
          </label>
          <label className={labelCls}>
            {t("Owner")}
            <Input
              value={form.owner}
              onChange={(e) => setForm({ ...form, owner: e.target.value })}
              placeholder="platform"
            />
          </label>
        </div>
        <label className="flex items-start gap-2 text-sm text-foreground/90">
          <input
            type="checkbox"
            className="mt-0.5"
            checked={!form.ai_allowed}
            onChange={(event) => setForm({ ...form, ai_allowed: !event.target.checked })}
          />
          <span className="grid gap-0.5">
            <span className="font-medium">{t("Human operators only")}</span>
            <span className="text-xs font-normal leading-snug text-muted-foreground">
              {t("Refuse MCP, daemon and other AI sources on this host. The desktop app and CLI stay allowed.")}
            </span>
          </span>
        </label>
        <HostSelector
          hosts={otherHosts}
          value={form.jump_host}
          onChange={(value) => setForm({ ...form, jump_host: value })}
          label={t("Jump host (bastion)")}
          allowEmpty
          emptyOption={t("None")}
          optionLabel={(h) => `${h.name} (${h.host})`}
          shell="plain"
        />
        <label className={labelCls}>
          {t("Proxy")}
          <Select
            value={form.proxy_id}
            onChange={(e) => setForm({ ...form, proxy_id: e.target.value })}
          >
            <option value="">{t("Direct connection")}</option>
            {form.proxy_id && !proxies.some((proxy) => proxy.id === form.proxy_id) && (
              <option value={form.proxy_id} disabled>{t("Missing proxy: {id}", { id: form.proxy_id })}</option>
            )}
            {proxies.map((proxy) => (
              <option key={proxy.id} value={proxy.id}>
                {proxy.name} ({proxy.protocol} {proxy.host}:{proxy.port})
              </option>
            ))}
          </Select>
        </label>
        <Button variant="secondary" type="submit" block disabled={saving}>
          <FileKey size={16} />
          {saving ? t("Saving...") : isEditing ? t("Update host") : t("Save host")}
        </Button>
      </form>
    </Card>
  );
}

export default memo(AddHostForm);
