---
name: connect-computer
description: Connect any remote computer, VM, or cloud sandbox provider to Serein using the 4-rung onboarding ladder (MCP -> SSH/CLI -> REST SandboxSpec -> Sandboxed stdio JSON-RPC adapter) with mandatory device_probe verification.
license: MIT
---

# Connecting a Computer or Sandbox

When the user asks to connect a cloud VM or SSH machine, call `device_connect_card` right in chat so they can pick a provider or enter their key/SSH target in Serein's Keychain-backed UI card (never send them to Settings, and never ask them to paste API keys into plain chat text). For unknown providers, follow the 4-rung ladder below and never save a device or `SandboxSpec` until `device_probe` passes.

## The 4-Rung Onboarding Ladder

### Rung 1: Compute-Capable MCP Server
1. Check if the provider ships an HTTPS MCP server (or if one is already connected in `PluginHost`).
2. If it offers compute/shell tools (`exec`, `shell`, `sandbox`, `terminal`, `computer`), connect it via Serein's MCP connection flow (`MCPServerConnection`) so `DeviceAdapterBridge` tags it as a `.mcp` device.

### Rung 2: SSH or CLI (`ShellTransport`)
1. Check if the machine is reachable over SSH:
   - Existing `~/.ssh/config` host aliases (`SSHConfigHosts`).
   - Tailscale peers from `tailscale status --json` (`TailscaleDiscovery`).
   - Direct `user@host[:port]` (`SSHTarget.parse`).
2. If the provider gives an SSH destination (or CLI that opens SSH), register a `.shell` `Device` and verify with `ShellTransport.probe`.

### Rung 3: Declarative REST `SandboxSpec` (`RestSandboxTransport`)
1. Check `Catalog/devices-catalog.json` first (Agent37, E2B, Daytona, Fly Sprites, exe.dev, Modal, Blaxel, Vercel Sandbox, OpenSandbox).
2. For an unknown REST provider, inspect its API docs and author a `SandboxSpec` JSON in `Library/devices/providers/<id>.json`:
   - `id`: lowercase slug (`[a-z0-9.-]+`).
   - `allowedHosts`: exact HTTPS API hostnames (no wildcards, no local/metadata IPs).
   - `keychainID`: `device.<slug>`.
   - `create`, `exec`, `pause`, `delete`: `HTTPActionSpec` entries using `https://` URLs checked by `ProviderAddress`.
   - **Never** put plaintext API keys or tokens in the JSON, prompts, URLs, or `sshHostTemplate`. Always use `{{key}}` in headers or request bodies; `RestSandboxTransport` injects the secret from macOS Keychain in memory only.

### Rung 4: Sandboxed Stdio JSON-RPC Adapter (`DeviceAdapterBridge`)
1. Only when a provider has no MCP, no SSH, and no clean REST `exec` endpoint (e.g. WebSocket/SDK-only), build or register a 5-method stdio JSON-RPC 2.0 adapter:
   - `device/probe`
   - `device/exec`
   - `device/readFile`
   - `device/writeFile`
   - `device/stop`
2. Run the adapter inside `PluginSandbox` (`/usr/bin/sandbox-exec`) with `PluginEgress(allowed: allowedHosts)` so all outbound traffic is pinned to the declared hosts.

## Mandatory `device_probe` Gate (Before Saving)

Before saving any new `Device` or custom `SandboxSpec`:
1. Run `device_probe`:
   - Executes `echo serein_ok && uname -sm` and a temp-file write/read/delete round-trip.
   - Allows up to **3 auto-heal retries** (`probeWithAutoHeal`) if the sandbox needs a fresh session or warm-up.
2. Only persist to `Library/devices/registry.json` and `Library/devices/providers/<id>.json` once `device_probe` returns `ok == true`.
