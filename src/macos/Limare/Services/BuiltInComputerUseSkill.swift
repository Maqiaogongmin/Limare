import Foundation

enum BuiltInComputerUseSkill {
    static let skillID = "computer-use"
    static let mcpServerID = "cua-driver"
    static let version = "1.0.0"
    static let externalAppBinaryPath = "/Applications/CuaDriver.app/Contents/MacOS/cua-driver"
    static let bundledHelperRelativePath = "Contents/Helpers/\(mcpServerID)"
    static let legacyPreferencesFileName = "computer_use_preferences_v1.json"
    static let defaultMCPArgs = ["mcp"]

    static func targetDirectoryURL(fileManager: FileManager = .default) -> URL {
        SkillScanner.builtInSkillsRoot(fileManager: fileManager)
            .appendingPathComponent(skillID, isDirectory: true)
    }

    /// Idempotently syncs the built-in `computer-use` extension card skill to Application Support
    /// only when missing or outdated. Callers using custom test roots should skip this.
    static func syncIfNeeded(fileManager: FileManager = .default) {
        SkillScanner.syncBuiltInSkill(
            id: skillID,
            version: version,
            markdownContent: markdownContent,
            fileManager: fileManager
        )
    }

    static let markdownContent: String = """
---
name: Computer Use
description: Observe the screen and control Mac apps directly via cua-driver MCP.
version: \(version)
icon: display
color: slate
examples:
  - "Open System Settings and check my battery health"
  - "Inspect the currently active app window and summarize what is on screen"
  - "Check if cua-driver has an update available and update it if needed"
mcp_servers:
  - \(mcpServerID)
---

# Computer Use (`cua-driver` MCP)

This extension card exposes native macOS desktop observation and control through the `cua-driver` stdio MCP server.

## Tool Discovery

`cua-driver` tools (`mcp__cua-driver__*`) live in the deferred tool pool so they add zero prompt overhead when unused. Load only the tools you need with `tool_search` (for example, query `"cua-driver"` or specific keywords like `"screenshot"`, `"click"`, `"window"`, or `"app"`).

## Operating Guidelines

- **Choose the best channel first**: Prefer an existing connector, app API, CLI, or `browser_use` (for web tasks where its session fits) before driving a GUI. Honor a user's explicit request to use a particular app or window.
- **Inspect before acting**: List apps/windows and inspect accessibility elements first; take a screenshot when visual verification is needed, and use coordinate clicks only when an element reference is unavailable.
- **Verify outcomes**: Check the resulting window state or screenshot before reporting what happened.
- **Ask before irreversible actions**: Before anything consequential the user did not clearly ask for (sending messages, purchasing, deleting, changing system security settings), ask the user first.
- **Never handle secrets or security dialogs**: Never type or read passwords, Keychain prompts, password managers, or macOS security dialogs; ask the user to complete those steps directly.
- **macOS TCC permissions**: If `cua-driver` reports missing Screen Recording or Accessibility permission, guide the user to **System Settings → Privacy & Security → Screen Recording / Accessibility** and enable the matching app:
  - `Limare` when running the bundled fallback helper (`Limare.app/Contents/Helpers/cua-driver --direct`).
  - `CuaDriver` when running the external app (`/Applications/CuaDriver.app`).

## Update

Limare automatically prefers an externally installed `/Applications/CuaDriver.app/Contents/MacOS/cua-driver` (or a `cua-driver` binary on `PATH`) over its bundled fallback helper so `cua-driver` can be updated independently without touching `Limare.app`'s code signature.

1. **Check version and updates** via `shell_execute`:
   Prefer `/Applications/CuaDriver.app/Contents/MacOS/cua-driver`, then `cua-driver` on `PATH`, else `Limare.app/Contents/Helpers/cua-driver`. Run:
   ```sh
   cua-driver --version
   cua-driver check-update --json
   ```
2. **Apply an available update** (use `sandbox_permissions: "require_escalated"` with a clear justification):
   ```sh
   cua-driver update --apply --json
   ```
   This installs or updates `/Applications/CuaDriver.app`, which Limare automatically picks up on reconnect/launch without modifying `Limare.app`.
3. **Reconnect the live MCP server**:
   Call `mcp_manage(action: "reconnect", server_id: "cua-driver")`.
4. **First-time permission note**:
   When switching from Limare's bundled helper to `/Applications/CuaDriver.app` for the first time, macOS may ask once to grant Screen Recording and Accessibility permissions to `CuaDriver.app`.
5. **Optional periodic checks**:
   If the user asks for periodic automatic update checks, offer to create a recurring check with `schedule_manage`.
"""
}
