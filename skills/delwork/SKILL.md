---
name: delwork
description: Queue large, obsolete, or deletion-blocked files and folders on Windows into delWork for human-reviewed removal. Use when an agent needs to register verified deletion candidates or inspect the pending deletion queue without deleting directly; never execute deletion or UAC elevation from the agent.
license: MIT
---

# delWork

Queue deletion candidates on Windows through `delWork` so an agent never deletes large artifacts, legacy directories, or permission-blocked items directly. The agent verifies and queues targets; the human reviews and approves actual deletion from the terminal or Windows notification tray.

## Prepare the CLI

Resolve `<skill-directory>` to the absolute directory containing this `SKILL.md`. Do not assume a particular agent's installation path. Run the setup script once per session and keep its returned executable path.

Windows PowerShell:

```powershell
$delWork = & '<skill-directory>/scripts/setup.ps1'
& $delWork -Version
& $delWork -List
```

Setup downloads the pinned Windows release from `kamedesuyo/delwork` on GitHub, verifies the bundled SHA-256 checksums for both the archive and extracted files, and caches them outside the skill folder (`%LOCALAPPDATA%\delWork\cache`, overridable via `DELWORK_CACHE_DIR`). Subsequent calls verify and reuse the cache without network access. It does not modify `PATH` or require administrator rights.

If setup fails, report the actual dependency, network, platform, or checksum error. If the user already has a specific installed `delWork` command they asked to use, follow their instruction; otherwise use the resolved `$delWork` path.

## When to Queue vs. Delete Directly

- **Delete directly** only lightweight temporary files created during the current task after confirming they are not in use.
- **Queue with `delWork -Add`** when:
  - A deletion command was rejected by an approval review or failed due to permissions.
  - The target is a large obsolete directory, old layout, build residue, or archived copy that deserves human confirmation before permanent removal.
- Never queue targets based only on stale notes. Re-verify in the current workspace that the target is unused, has no active dependencies, and is not referenced by running processes.

## Queue and Inspect Workflow

Use the resolved `$delWork` executable for every command below:

1. Verify the target is unused and inspect its path, size, and contents.
2. Register the target with an absolute local path, concise reason, and concrete verification evidence:

   ```powershell
   & $delWork -Add -Path '<absolute-local-path>' -Reason '<why obsolete>' -Evidence '<verification or rejection record>'
   ```

3. Inspect the queue without modifying files:

   ```powershell
   & $delWork -List
   & $delWork -List -Json
   & $delWork -List -Id <12-char-id>
   ```

4. Report to the user that the target was registered in `delWork`, stating:
   - Absolute path
   - Summary of contents and size
   - Active usage / dependency check result
   - Reason for queuing

## Queue Location

`delWork` resolves `delWork.pending.json` in this order:
1. `-QueuePath <path>`
2. `DELWORK_QUEUE_PATH` environment variable
3. `delWork.pending.json` next to the script (if already present)
4. `%LOCALAPPDATA%\delWork\delWork.pending.json` (default, auto-initialized)

Because the CLI, skill, and notification tray (`delWork-tray.exe`) share `%LOCALAPPDATA%\delWork\delWork.pending.json`, entries queued by the agent appear immediately for human review.

## Strict Safety Rules

- **Agent scope is `-Add`, `-List`, `-Init`, and `-Version` only.**
- **Do NOT run bare `delWork`, `-Apply`, `-TrayApply`, or attempt UAC elevation from the agent.**
- Do not edit `delWork.pending.json` manually to bypass path validation, fingerprint checks, or protected-path guards.
- Do not bypass `delWork` rejection errors (protected path, `.git` / worktree, symlink / junction traversal, OneDrive sync root, or locked file) by falling back to `Remove-Item -Force`. Report the reason to the user instead.

For full CLI options, tray app setup, and protected-path configuration, see the [delWork README](https://github.com/kamedesuyo/delwork#readme).
