import * as monaco from "monaco-editor/editor";
import "monaco-editor/features/register.all";
import "monaco-editor/languages/definitions/register.all";
import { jsonDefaults } from "monaco-editor/languages/features/json/register";
import EditorWorker from "monaco-editor/editor/editor.worker?worker";
import { loader } from "@monaco-editor/react";

// The desktop CSP blocks the default CDN loader. Bundle the editor and syntax
// definitions locally, without the full language services and their workers.
// JSON supplies its tokenizer through the language service registration.
let configured = false;

export function ensureMonacoConfigured() {
  if (configured) return;
  configured = true;

  jsonDefaults.setModeConfiguration({ tokens: true });
  (globalThis as unknown as { MonacoEnvironment: monaco.Environment }).MonacoEnvironment = {
    getWorker: () => new EditorWorker(),
  };
  loader.config({ monaco });
}
