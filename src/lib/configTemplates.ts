// V4-3: built-in config templates. The single source of truth is
// `config-templates.json`, imported both here (desktop UI) and by the Rust
// crate (`src-tauri/src/config_templates.rs`), so the two surfaces cannot
// drift. Each applies a `policy.toml` (escalation rules layered on top of the
// built-in classifier — policy can only ESCALATE risk, never downgrade) and an
// `execution_limits.toml`; applying a template writes those two files and takes
// a rollback snapshot first.
//
// Caveat surfaced in the UI, not hidden here: policy.toml is read through an
// mtime-cached cache, so it applies live; execution_limits.toml is only read
// once at daemon startup today, so a limits change needs a daemon restart.

import rawTemplates from "./config-templates.json";

export type ConfigTemplate = {
  id: string;
  name: string;
  description: string;
  policyToml: string;
  limitsToml: string;
};

export const CONFIG_TEMPLATES: ConfigTemplate[] = rawTemplates;
