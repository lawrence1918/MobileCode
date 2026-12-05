import Foundation

/// Writes or removes native CLI config-file relay settings inside the Debian guest (config-file-only,
/// zero proxy server). Modeled directly after `cc-switch`'s direct live projections.
///
/// The payload (including the API key) is passed exclusively through `MC_RELAY_PAYLOAD` in the process
/// environment, never via command-line arguments, and secret-bearing config files are written atomically
/// with mode `0600`.
public enum HarnessRelayConfigWriter {
    public struct Payload: Codable, Equatable, Sendable {
        public let action: String // "apply" | "disable" | "check"
        public let provider: String // AgentProviderKind.rawValue
        public let displayHost: String?
        public let effectiveURL: String?
        public let apiKey: String?
        public let claudeAuthEnvVar: String?
        public let claudeDisableExperimentalBetas: Bool?
        public let codexWireAPI: String?
        public let codexDisableWebSearch: Bool?
        public let agyWireProtocol: String?
        public let openCodeNPM: String?
        public let dshAPI: String?
        public let defaultModel: String?
        public let models: [String]?
    }

    public static func makeApplyPayload(spec: ResolvedRelaySpec, apiKey: String) -> Payload {
        Payload(
            action: "apply",
            provider: spec.kind.rawValue,
            displayHost: spec.displayHost,
            effectiveURL: spec.effectiveURL,
            apiKey: apiKey,
            claudeAuthEnvVar: spec.claudeAuthEnvVar,
            claudeDisableExperimentalBetas: spec.claudeDisableExperimentalBetas,
            codexWireAPI: spec.codexWireAPI,
            codexDisableWebSearch: spec.codexDisableWebSearch,
            agyWireProtocol: spec.agyWireProtocol,
            openCodeNPM: spec.openCodeNPM,
            dshAPI: spec.dshAPI,
            defaultModel: spec.defaultModel,
            models: spec.models
        )
    }

    public static func makeDisablePayload(for kind: AgentProviderKind, clearClaudeBetas: Bool = false) -> Payload {
        Payload(
            action: "disable",
            provider: kind.rawValue,
            displayHost: nil,
            effectiveURL: nil,
            apiKey: nil,
            claudeAuthEnvVar: nil,
            claudeDisableExperimentalBetas: clearClaudeBetas,
            codexWireAPI: nil,
            codexDisableWebSearch: nil,
            agyWireProtocol: nil,
            openCodeNPM: nil,
            dshAPI: nil,
            defaultModel: nil,
            models: nil
        )
    }

    public static func makeCheckPayload(for kind: AgentProviderKind) -> Payload {
        Payload(
            action: "check",
            provider: kind.rawValue,
            displayHost: nil,
            effectiveURL: nil,
            apiKey: nil,
            claudeAuthEnvVar: nil,
            claudeDisableExperimentalBetas: nil,
            codexWireAPI: nil,
            codexDisableWebSearch: nil,
            agyWireProtocol: nil,
            openCodeNPM: nil,
            dshAPI: nil,
            defaultModel: nil,
            models: nil
        )
    }

    public static func encodePayload(_ payload: Payload) throws -> String {
        let data = try JSONEncoder().encode(payload)
        guard let str = String(data: data, encoding: .utf8) else {
            throw HarnessRelayError.configWriteFailed("payload UTF-8 encoding failed")
        }
        return str
    }

    /// Shell command executed in the guest via `exec.run` with `MC_RELAY_PAYLOAD` in `env`.
    public static let execCommand: String = "node -e \"$MC_RELAY_SCRIPT\""

    /// Zero-dependency Node.js script that patches each CLI's native config file in place.
    /// Exposed as `public static` so unit tests can execute it directly against temporary `$HOME` directories.
    public static let nodeScript: String = #"""
'use strict';
const fs = require('node:fs');
const path = require('node:path');

const HOME = process.env.HOME || '/root';
const raw = process.env.MC_RELAY_PAYLOAD;
if (!raw) {
  console.error('MC_RELAY_PAYLOAD is empty');
  process.exit(2);
}
const payload = JSON.parse(raw);

function ensureDir(dir) {
  fs.mkdirSync(dir, { recursive: true });
}

function atomicWritePrivate(filePath, content) {
  ensureDir(path.dirname(filePath));
  const tmp = `${filePath}.mc-tmp.${process.pid}.${Date.now()}`;
  fs.writeFileSync(tmp, content, { encoding: 'utf8', mode: 0o600 });
  try { fs.chmodSync(tmp, 0o600); } catch {}
  fs.renameSync(tmp, filePath);
}

function readTextIfExists(filePath) {
  try {
    return fs.readFileSync(filePath, 'utf8');
  } catch (err) {
    if (err && err.code === 'ENOENT') return null;
    throw err;
  }
}

// Strips // and /* */ comments and trailing commas for JSONC (opencode.jsonc, etc.).
function stripJsonc(text) {
  let out = '';
  let inStr = false;
  let quote = '';
  let esc = false;
  let i = 0;
  while (i < text.length) {
    const ch = text[i];
    const next = text[i + 1];
    if (inStr) {
      out += ch;
      if (esc) { esc = false; }
      else if (ch === '\\') { esc = true; }
      else if (ch === quote) { inStr = false; }
      i += 1;
      continue;
    }
    if (ch === '"' || ch === "'") {
      inStr = true;
      quote = ch;
      out += ch;
      i += 1;
      continue;
    }
    if (ch === '/' && next === '/') {
      i += 2;
      while (i < text.length && text[i] !== '\n') i += 1;
      continue;
    }
    if (ch === '/' && next === '*') {
      i += 2;
      while (i < text.length && !(text[i] === '*' && text[i + 1] === '/')) i += 1;
      i += 2;
      continue;
    }
    out += ch;
    i += 1;
  }
  return out.replace(/,\s*([}\]])/g, '$1');
}

function readJsonObject(filePath) {
  const txt = readTextIfExists(filePath);
  if (!txt || !txt.trim()) return {};
  try {
    const parsed = JSON.parse(txt);
    return parsed && typeof parsed === 'object' && !Array.isArray(parsed) ? parsed : {};
  } catch {
    const parsed = JSON.parse(stripJsonc(txt));
    return parsed && typeof parsed === 'object' && !Array.isArray(parsed) ? parsed : {};
  }
}

// ============================================================
// 1. Claude Code: ~/.claude/settings.json + ~/.claude.json
// ============================================================
const CLAUDE_RELAY_ENV_KEYS = [
  'ANTHROPIC_BASE_URL',
  'ANTHROPIC_AUTH_TOKEN',
  'ANTHROPIC_API_KEY',
  'ANTHROPIC_MODEL',
  'ANTHROPIC_SMALL_FAST_MODEL',
  'ANTHROPIC_DEFAULT_OPUS_MODEL',
  'ANTHROPIC_DEFAULT_SONNET_MODEL',
  'ANTHROPIC_DEFAULT_HAIKU_MODEL',
];

function handleClaude() {
  const settingsPath = path.join(HOME, '.claude', 'settings.json');
  const claudeJsonPath = path.join(HOME, '.claude.json');

  if (payload.action === 'check') {
    const doc = readJsonObject(settingsPath);
    const env = doc.env && typeof doc.env === 'object' ? doc.env : {};
    const hasUrl = typeof env.ANTHROPIC_BASE_URL === 'string' && env.ANTHROPIC_BASE_URL.trim().length > 0;
    const hasKey = (typeof env.ANTHROPIC_AUTH_TOKEN === 'string' && env.ANTHROPIC_AUTH_TOKEN.trim().length > 0) ||
                   (typeof env.ANTHROPIC_API_KEY === 'string' && env.ANTHROPIC_API_KEY.trim().length > 0);
    process.exit(hasUrl && hasKey ? 0 : 1);
  }

  const doc = readJsonObject(settingsPath);
  const env = doc.env && typeof doc.env === 'object' && !Array.isArray(doc.env) ? { ...doc.env } : {};
  for (const k of CLAUDE_RELAY_ENV_KEYS) {
    delete env[k];
  }

  if (payload.action === 'apply') {
    env.ANTHROPIC_BASE_URL = payload.effectiveURL;
    const authVar = payload.claudeAuthEnvVar === 'ANTHROPIC_API_KEY' ? 'ANTHROPIC_API_KEY' : 'ANTHROPIC_AUTH_TOKEN';
    env[authVar] = payload.apiKey;
    if (payload.defaultModel && payload.defaultModel.trim()) {
      const m = payload.defaultModel.trim();
      env.ANTHROPIC_MODEL = m;
      env.ANTHROPIC_SMALL_FAST_MODEL = m;
      env.ANTHROPIC_DEFAULT_OPUS_MODEL = m;
      env.ANTHROPIC_DEFAULT_SONNET_MODEL = m;
      env.ANTHROPIC_DEFAULT_HAIKU_MODEL = m;
    }
    if (payload.claudeDisableExperimentalBetas) {
      env.CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS = '1';
    } else if (env.CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS === '1') {
      delete env.CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS;
    }
    doc.env = env;
    atomicWritePrivate(settingsPath, JSON.stringify(doc, null, 2) + '\n');

    // Mirrors cc-switch claude_mcp.rs: skip interactive first-run onboarding when using relay.
    const claudeJson = readJsonObject(claudeJsonPath);
    if (claudeJson.hasCompletedOnboarding !== true) {
      claudeJson.hasCompletedOnboarding = true;
      atomicWritePrivate(claudeJsonPath, JSON.stringify(claudeJson, null, 2) + '\n');
    }
    return;
  }

  if (payload.action === 'disable') {
    if (payload.claudeDisableExperimentalBetas && env.CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS === '1') {
      delete env.CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS;
    }
    if (Object.keys(env).length === 0) {
      delete doc.env;
    } else {
      doc.env = env;
    }
    if (readTextIfExists(settingsPath) !== null) {
      atomicWritePrivate(settingsPath, JSON.stringify(doc, null, 2) + '\n');
    }
  }
}

// ============================================================
// 2. Codex: ~/.codex/config.toml
// ============================================================
function parseTomlSections(text) {
  const lines = text ? text.replace(/\r\n/g, '\n').split('\n') : [];
  // Remove trailing empty line created by final newline so join('\n') stays clean.
  if (lines.length > 0 && lines[lines.length - 1] === '') lines.pop();
  const top = [];
  const sections = [];
  let cur = null;
  for (const line of lines) {
    const m = line.match(/^\s*\[([^\[\]]+)\]\s*(?:#.*)?$/);
    if (m && !line.trim().startsWith('[[')) {
      cur = { header: m[1].trim(), lines: [line] };
      sections.push(cur);
    } else if (cur) {
      cur.lines.push(line);
    } else {
      top.push(line);
    }
  }
  return { top, sections };
}

function tomlKeyOfLine(line) {
  const m = line.match(/^\s*([A-Za-z0-9_-]+)\s*=/);
  return m ? m[1] : null;
}

function isCodexCustomHeader(header) {
  const h = header.replace(/["']/g, '').trim();
  return h === 'model_providers.custom' || h.startsWith('model_providers.custom.');
}

function handleCodex() {
  const configPath = path.join(HOME, '.codex', 'config.toml');
  const existing = readTextIfExists(configPath);

  if (payload.action === 'check') {
    if (!existing) process.exit(1);
    const { top, sections } = parseTomlSections(existing);
    const hasSelector = top.some((l) => /^\s*model_provider\s*=\s*"custom"/.test(l));
    const customSec = sections.find((s) => isCodexCustomHeader(s.header));
    const hasUrl = customSec && customSec.lines.some((l) => /^\s*base_url\s*=\s*"[^"]+"/.test(l));
    const hasTok = customSec && customSec.lines.some((l) => /^\s*experimental_bearer_token\s*=\s*"[^"]+"/.test(l));
    process.exit(hasSelector && hasUrl && hasTok ? 0 : 1);
  }

  const { top, sections } = parseTomlSections(existing || '');
  const filteredSections = sections.filter((s) => !isCodexCustomHeader(s.header));

  if (payload.action === 'apply') {
    const dropTopKeys = new Set([
      'model_provider',
      'openai_base_url',
      'experimental_bearer_token',
      'base_url',
      'wire_api',
    ]);
    const nextTop = [];
    for (const line of top) {
      const k = tomlKeyOfLine(line);
      if (k && dropTopKeys.has(k)) continue;
      if (k === 'model' && (payload.defaultModel || line.includes('# mobilecode-relay'))) continue;
      if (k === 'web_search' && (payload.codexDisableWebSearch || line.includes('# mobilecode-relay'))) continue;
      nextTop.push(line);
    }
    while (nextTop.length > 0 && nextTop[nextTop.length - 1].trim() === '') nextTop.pop();

    const insertTop = [`model_provider = "custom"`];
    if (payload.defaultModel && payload.defaultModel.trim()) {
      insertTop.push(`model = ${JSON.stringify(payload.defaultModel.trim())} # mobilecode-relay`);
    }
    if (payload.codexDisableWebSearch) {
      insertTop.push(`web_search = "disabled" # mobilecode-relay`);
    }
    const mergedTop = [...insertTop, ...nextTop];

    const customTable = [
      '[model_providers.custom]',
      `name = ${JSON.stringify(payload.displayHost || 'Custom Relay')}`,
      `base_url = ${JSON.stringify(payload.effectiveURL)}`,
      `wire_api = ${JSON.stringify(payload.codexWireAPI || 'responses')}`,
      `experimental_bearer_token = ${JSON.stringify(payload.apiKey)}`,
      'requires_openai_auth = false',
    ];

    const blocks = [];
    if (mergedTop.length > 0) blocks.push(mergedTop.join('\n'));
    blocks.push(customTable.join('\n'));
    for (const sec of filteredSections) {
      const secLines = [...sec.lines];
      while (secLines.length > 0 && secLines[secLines.length - 1].trim() === '') secLines.pop();
      blocks.push(secLines.join('\n'));
    }
    atomicWritePrivate(configPath, blocks.join('\n\n') + '\n');
    return;
  }

  if (payload.action === 'disable') {
    if (existing === null) return;
    const nextTop = [];
    for (const line of top) {
      const k = tomlKeyOfLine(line);
      if (k === 'model_provider' && /^\s*model_provider\s*=\s*"custom"/.test(line)) continue;
      if ((k === 'model' || k === 'web_search') && line.includes('# mobilecode-relay')) continue;
      nextTop.push(line);
    }
    while (nextTop.length > 0 && nextTop[nextTop.length - 1].trim() === '') nextTop.pop();
    const blocks = [];
    if (nextTop.length > 0) blocks.push(nextTop.join('\n'));
    for (const sec of filteredSections) {
      const secLines = [...sec.lines];
      while (secLines.length > 0 && secLines[secLines.length - 1].trim() === '') secLines.pop();
      blocks.push(secLines.join('\n'));
    }
    atomicWritePrivate(configPath, blocks.length > 0 ? blocks.join('\n\n') + '\n' : '');
  }
}

// ============================================================
// 3. Antigravity (agy): ~/.gemini/config/config.json
// ============================================================
function handleAntigravity() {
  const configPath = path.join(HOME, '.gemini', 'config', 'config.json');

  if (payload.action === 'check') {
    const doc = readJsonObject(configPath);
    const gw = doc.gateway && typeof doc.gateway === 'object' ? doc.gateway : null;
    const ok = !!(gw && gw.enabled === true && typeof gw.url === 'string' && gw.url.trim() && typeof gw.apiKey === 'string' && gw.apiKey.trim());
    process.exit(ok ? 0 : 1);
  }

  const doc = readJsonObject(configPath);
  if (payload.action === 'apply') {
    const wire = payload.agyWireProtocol === 'openai' ? 'openai' : 'genai';
    const gateway = {
      enabled: true,
      url: payload.effectiveURL,
      apiKey: payload.apiKey,
      wireProtocol: wire,
    };
    // Mirrors cc-switch agy.rs: agy sends Authorization: Bearer; add x-goog-api-key fallback for genai relays.
    if (wire === 'genai') {
      gateway.customHeaders = { 'x-goog-api-key': payload.apiKey };
    }
    doc.gateway = gateway;
    if (payload.defaultModel && payload.defaultModel.trim()) {
      const m = payload.defaultModel.trim();
      doc.models = {
        defaultModelId: m,
        list: [{ modelId: m, displayName: m }],
      };
    } else {
      delete doc.models;
    }
    atomicWritePrivate(configPath, JSON.stringify(doc, null, 2) + '\n');
    return;
  }

  if (payload.action === 'disable') {
    if (readTextIfExists(configPath) === null) return;
    delete doc.gateway;
    delete doc.models;
    atomicWritePrivate(configPath, JSON.stringify(doc, null, 2) + '\n');
  }
}

// ============================================================
// 4. OpenCode: ~/.config/opencode/opencode.json(c)
// ============================================================
const OPENCODE_PROVIDER_ID = 'mobilecode-relay';

function resolveOpenCodeConfigPath() {
  const dir = path.join(HOME, '.config', 'opencode');
  const jsonc = path.join(dir, 'opencode.jsonc');
  if (fs.existsSync(jsonc)) return jsonc;
  return path.join(dir, 'opencode.json');
}

function handleOpenCode() {
  const configPath = resolveOpenCodeConfigPath();

  if (payload.action === 'check') {
    const doc = readJsonObject(configPath);
    const p = doc.provider && doc.provider[OPENCODE_PROVIDER_ID];
    const ok = !!(p && p.options && typeof p.options.baseURL === 'string' && p.options.baseURL.trim() && typeof p.options.apiKey === 'string' && p.options.apiKey.trim());
    process.exit(ok ? 0 : 1);
  }

  const doc = readJsonObject(configPath);
  if (payload.action === 'apply') {
    if (!doc.$schema) doc.$schema = 'https://opencode.ai/config.json';
    if (!doc.provider || typeof doc.provider !== 'object' || Array.isArray(doc.provider)) {
      doc.provider = {};
    }
    const modelsMap = {};
    const list = Array.isArray(payload.models) ? payload.models : [];
    for (const id of list) {
      if (typeof id === 'string' && id.trim()) {
        modelsMap[id.trim()] = { name: id.trim() };
      }
    }
    if (payload.defaultModel && payload.defaultModel.trim()) {
      const m = payload.defaultModel.trim();
      if (!modelsMap[m]) modelsMap[m] = { name: m };
    }
    doc.provider[OPENCODE_PROVIDER_ID] = {
      npm: payload.openCodeNPM || '@ai-sdk/openai-compatible',
      name: `Relay (${payload.displayHost || 'Custom'})`,
      options: {
        baseURL: payload.effectiveURL,
        apiKey: payload.apiKey,
      },
      models: modelsMap,
    };
    const defaultModel = (payload.defaultModel && payload.defaultModel.trim()) || Object.keys(modelsMap)[0];
    if (defaultModel) {
      doc.model = `${OPENCODE_PROVIDER_ID}/${defaultModel}`;
    }
    atomicWritePrivate(configPath, JSON.stringify(doc, null, 2) + '\n');
    return;
  }

  if (payload.action === 'disable') {
    if (readTextIfExists(configPath) === null) return;
    if (doc.provider && typeof doc.provider === 'object') {
      delete doc.provider[OPENCODE_PROVIDER_ID];
      if (Object.keys(doc.provider).length === 0) delete doc.provider;
    }
    if (typeof doc.model === 'string' && doc.model.startsWith(`${OPENCODE_PROVIDER_ID}/`)) {
      delete doc.model;
    }
    atomicWritePrivate(configPath, JSON.stringify(doc, null, 2) + '\n');
  }
}

// ============================================================
// 5. DeepSeek Harness (dsh): ~/.dsh/.credentials.yaml + ~/.dsh/profiles/{acp,web,...}/cordis.patch.yml
// ============================================================
const DSH_PROVIDER_ID = 'mobilecode-relay';
const DSH_CRED_REF = 'MOBILECODE_DSH_RELAY';

function dshProfilePaths() {
  const base = path.join(HOME, '.dsh', 'profiles');
  const always = ['acp', 'web'];
  const optional = ['desktop', 'headless'];
  const paths = always.map((n) => path.join(base, n, 'cordis.patch.yml'));
  for (const n of optional) {
    const p = path.join(base, n, 'cordis.patch.yml');
    if (fs.existsSync(p)) paths.push(p);
  }
  return paths;
}

function updateDshCredentialsYaml(text, apiKeyOrNull) {
  if (!text || !text.trim()) {
    if (!apiKeyOrNull) return null;
    return `version: 1\nrefs:\n  ${DSH_CRED_REF}: ${JSON.stringify(apiKeyOrNull)}\nrecords: {}\n`;
  }
  const lines = text.replace(/\r\n/g, '\n').split('\n');
  if (lines.length > 0 && lines[lines.length - 1] === '') lines.pop();

  const out = [];
  let inRefs = false;
  let sawRefs = false;
  let inserted = false;

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (/^refs\s*:\s*\{\s*\}\s*$/.test(line)) {
      sawRefs = true;
      if (apiKeyOrNull) {
        out.push('refs:');
        out.push(`  ${DSH_CRED_REF}: ${JSON.stringify(apiKeyOrNull)}`);
        inserted = true;
      } else {
        out.push(line);
      }
      continue;
    }
    if (/^refs\s*:\s*$/.test(line)) {
      sawRefs = true;
      inRefs = true;
      out.push(line);
      continue;
    }
    if (inRefs) {
      if (line.length > 0 && !/^\s/.test(line)) {
        if (apiKeyOrNull && !inserted) {
          out.push(`  ${DSH_CRED_REF}: ${JSON.stringify(apiKeyOrNull)}`);
          inserted = true;
        }
        inRefs = false;
        out.push(line);
        continue;
      }
      if (new RegExp(`^\\s+${DSH_CRED_REF}\\s*:`).test(line)) {
        if (apiKeyOrNull) {
          out.push(`  ${DSH_CRED_REF}: ${JSON.stringify(apiKeyOrNull)}`);
          inserted = true;
        }
        continue;
      }
      out.push(line);
      continue;
    }
    out.push(line);
  }

  if (inRefs && apiKeyOrNull && !inserted) {
    out.push(`  ${DSH_CRED_REF}: ${JSON.stringify(apiKeyOrNull)}`);
    inserted = true;
  }
  if (!sawRefs && apiKeyOrNull) {
    out.push('refs:');
    out.push(`  ${DSH_CRED_REF}: ${JSON.stringify(apiKeyOrNull)}`);
  }
  return out.join('\n') + '\n';
}

function buildDshProviderYamlBlock(indent) {
  const pad = ' '.repeat(indent);
  const p2 = ' '.repeat(indent + 2);
  const p4 = ' '.repeat(indent + 4);
  const p6 = ' '.repeat(indent + 6);
  const lines = [
    `${pad}${DSH_PROVIDER_ID}:`,
    `${p2}displayName: ${JSON.stringify(`Relay (${payload.displayHost || 'Custom'})`)}`,
    `${p2}api: ${JSON.stringify(payload.dshAPI || 'openai-completions')}`,
    `${p2}baseURL: ${JSON.stringify(payload.effectiveURL)}`,
    `${p2}apiKeyEnv: ${JSON.stringify(DSH_CRED_REF)}`,
    `${p2}models:`,
  ];
  const models = Array.isArray(payload.models) && payload.models.length > 0
    ? payload.models
    : ['deepseek-chat'];
  for (const m of models) {
    lines.push(`${p4}- id: ${JSON.stringify(m)}`);
    lines.push(`${p6}name: ${JSON.stringify(m)}`);
  }
  return lines;
}

function splitTopLevelYamlEntries(text) {
  const normalized = (text || '').replace(/\r\n/g, '\n');
  const lines = normalized.split('\n');
  if (lines.length > 0 && lines[lines.length - 1] === '') lines.pop();
  const headerLines = [];
  const entries = [];
  let cur = null;
  for (const line of lines) {
    if (line.startsWith('- ') || line.trimEnd() === '-') {
      cur = [line];
      entries.push(cur);
    } else if (cur) {
      cur.push(line);
    } else if (line.trim() !== '[]') {
      headerLines.push(line);
    }
  }
  return { headerLines, entries };
}

function entryIdOf(entryLines) {
  for (const line of entryLines) {
    const m = line.match(/^(?:-\s+|\s+)id\s*:\s*["']?([^"'\s#]+)["']?/);
    if (m) return m[1];
  }
  return null;
}

function patchLlmPiAiEntry(entryLines, includeRelay) {
  if (!entryLines) {
    if (!includeRelay) return null;
    return [
      '- id: llm-pi-ai',
      '  config:',
      '    providers:',
      ...buildDshProviderYamlBlock(6),
    ];
  }
  // Locate `providers:` line and its indentation, remove any existing `mobilecode-relay:` block, and re-insert if applying.
  let providersIdx = -1;
  let providersIndent = 4;
  for (let i = 0; i < entryLines.length; i++) {
    const m = entryLines[i].match(/^(\s+)providers\s*:\s*(\{\s*\})?\s*$/);
    if (m) {
      providersIdx = i;
      providersIndent = m[1].length;
      break;
    }
  }

  if (providersIdx === -1) {
    if (!includeRelay) return entryLines;
    // Append config/providers block under existing llm-pi-ai entry.
    const hasConfig = entryLines.some((l) => /^\s+config\s*:/.test(l));
    if (hasConfig) {
      return [...entryLines, '    providers:', ...buildDshProviderYamlBlock(6)];
    }
    return [...entryLines, '  config:', '    providers:', ...buildDshProviderYamlBlock(6)];
  }

  const out = [];
  let i = 0;
  let otherProvidersCount = 0;
  while (i < entryLines.length) {
    if (i === providersIdx) {
      const isFlowEmpty = /\{\s*\}\s*$/.test(entryLines[i]);
      out.push(`${' '.repeat(providersIndent)}providers:`);
      i += 1;
      if (!isFlowEmpty) {
        let childIndent = providersIndent + 2;
        let sawFirstChild = false;
        while (i < entryLines.length) {
          const line = entryLines[i];
          if (line.trim() !== '' && !line.trimStart().startsWith('#')) {
            const ind = line.match(/^(\s*)/)[1].length;
            if (ind <= providersIndent) break;
            if (!sawFirstChild) {
              childIndent = ind;
              sawFirstChild = true;
            }
            if (ind === childIndent && new RegExp(`^\\s{${childIndent}}${DSH_PROVIDER_ID}\\s*:`).test(line)) {
              // Skip existing mobilecode-relay block
              i += 1;
              while (i < entryLines.length) {
                const sub = entryLines[i];
                if (sub.trim() !== '' && !sub.trimStart().startsWith('#')) {
                  const subInd = sub.match(/^(\s*)/)[1].length;
                  if (subInd <= childIndent) break;
                }
                i += 1;
              }
              continue;
            }
            if (ind === childIndent && /^[^#\s][^:]*:/.test(line.trim())) {
              otherProvidersCount += 1;
            }
          }
          out.push(line);
          i += 1;
        }
        if (includeRelay) {
          out.push(...buildDshProviderYamlBlock(childIndent));
        }
      } else if (includeRelay) {
        out.push(...buildDshProviderYamlBlock(providersIndent + 2));
      }
      continue;
    }
    out.push(entryLines[i]);
    i += 1;
  }

  if (!includeRelay && otherProvidersCount === 0) {
    // If the llm-pi-ai entry now only contains empty config/providers, drop the whole entry cleanly.
    const meaningful = out.filter((l) => {
      const t = l.trim();
      return t && !t.startsWith('#') && t !== '- id: llm-pi-ai' && t !== 'config:' && t !== 'providers:';
    });
    if (meaningful.length === 0) return null;
    // Ensure valid YAML if other config keys exist alongside empty providers
    return out.map((l) => (/^\s+providers\s*:\s*$/.test(l) ? l.replace(/providers\s*:\s*$/, 'providers: {}') : l));
  }
  return out;
}

function handleDsh() {
  const credPath = path.join(HOME, '.dsh', '.credentials.yaml');
  const acpProfile = path.join(HOME, '.dsh', 'profiles', 'acp', 'cordis.patch.yml');

  if (payload.action === 'check') {
    const credText = readTextIfExists(credPath) || '';
    const profText = readTextIfExists(acpProfile) || '';
    const hasCred = new RegExp(`^\\s+${DSH_CRED_REF}\\s*:\\s*\\S+`, 'm').test(credText);
    const hasProv = new RegExp(`^\\s+${DSH_PROVIDER_ID}\\s*:`, 'm').test(profText);
    process.exit(hasCred && hasProv ? 0 : 1);
  }

  const includeRelay = payload.action === 'apply';
  const existingCred = readTextIfExists(credPath);
  const nextCred = updateDshCredentialsYaml(existingCred, includeRelay ? payload.apiKey : null);
  if (nextCred !== null) {
    atomicWritePrivate(credPath, nextCred);
  }

  const profiles = dshProfilePaths();
  for (const profPath of profiles) {
    const existing = readTextIfExists(profPath);
    if (!includeRelay && existing === null) continue;
    const { headerLines, entries } = splitTopLevelYamlEntries(existing || '');
    const nextEntries = [];
    let found = false;
    for (const entry of entries) {
      if (entryIdOf(entry) === 'llm-pi-ai') {
        found = true;
        const patched = patchLlmPiAiEntry(entry, includeRelay);
        if (patched) nextEntries.push(patched);
      } else {
        nextEntries.push(entry);
      }
    }
    if (!found && includeRelay) {
      const created = patchLlmPiAiEntry(null, true);
      if (created) nextEntries.push(created);
    }
    const header = headerLines.length > 0 ? headerLines.join('\n') + '\n' : '';
    const body = nextEntries.length > 0
      ? nextEntries.map((e) => e.join('\n')).join('\n') + '\n'
      : '[]\n';
    atomicWritePrivate(profPath, header + body);
  }
}

switch (payload.provider) {
  case 'claude-code':
    handleClaude();
    break;
  case 'codex':
    handleCodex();
    break;
  case 'antigravity':
    handleAntigravity();
    break;
  case 'opencode':
    handleOpenCode();
    break;
  case 'dsh':
    handleDsh();
    break;
  default:
    console.error(`Unsupported relay provider: ${payload.provider}`);
    process.exit(3);
}
"""#
}
