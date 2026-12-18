# Changelog

User-visible changes are recorded here. Version numbers correspond to the
application bundle.

## Unreleased

### Added

- Enable Hidden Mode in Settings → Controls («Управление» → «Скрытый режим»)
  to pause agent tracking, hide active sessions and stop drem hook recording.
  Only finite timers keep the Mac awake. An existing timer keeps its deadline.

### Fixed

- Keep the Sleep and Controls tabs visible in the macOS settings window.

## 1.7.0 — 2026-12-16

### Added

- Track local Codex tasks in ChatGPT for macOS and the CLI, including
  independent chats that share one host process. When available, the local
  Codex CLI daemon supplies a second check of known thread states.
- Count background agents and subagents separately. Claude Code now uses
  `SubagentStart` and `SubagentStop` hooks. Run the bundled installer again
  after upgrading to register them.
- Start a manual timer by moving the slider. When agent mode is also on,
  the Mac stays awake until both the timer and the last task finish. The moon
  cancels only the manual session. Battery, screen lock and lid settings apply.
- Show active projects and child agents in a compact panel with Liquid Glass
  on macOS 26 and later. A gold star shows when drem holds a sleep assertion.

### Changed

- Simplify the app to a native menu-bar panel and two settings tabs. Remove
  the island, animated agents, gestures, terminal navigation and their observers.
- Remove session-title indexing, public-message/action/attention parsing and
  the permission notification hook. Existing unrelated hooks are preserved.
- Remove pointer jiggling, decorative icon choices and the countdown refresh
  timer. Keep a static star, working-agent count and session end time.
- Restore the yellow star while wake prevention is active. Use the system color
  when off or paused. Update the image only when this state changes.
- Run the battery timer only while its cutoff is enabled and wake is held.
  Reuse it across unrelated preference changes.
- Skip unchanged hook configurations during installation. Existing third-party
  hooks and settings are preserved.

### Fixed

- Reconcile sessions after wake, missed file events and transcript replacement.
  Ignore delayed stop events from an earlier turn and duplicate activity.
- Keep the panel in place during agent mode activation. Changing or cancelling
  a timer during agent work preserves the existing sleep assertion.
- Expire wake ownership after 15 minutes without semantic progress, using a
  monotonic deadline. Process exit, suspension and PID reuse cannot retain work.
- Cache hook files and goal database fingerprints, filter unrelated events,
  reuse timestamp formatters, and handle transcript replacement/deletion.
- Restore the persistent sleep switch after normal quit or a crash through an
  event-driven child guard. Keep uncertain recovery state, bounded retries and
  operation identity. Checking sudo permission leaves sleep state unchanged.
- Preserve Codex and Claude work during compaction, including split continuation
  events, PreCompact/PostCompact and post-compaction SessionStart. Real completion
  still ends the task. Active Codex goals follow the same progress deadline.
- Open the tray panel on the first click, with no expanding animation.

## 1.6.0 — 2026-09-10

### Added

- Add an independent Away mode that requests the real macOS lock screen when the lid closes.
- Keep active agents running behind the lock screen, let the display sleep, and preserve the existing last-agent sleep release.
- Share one event-driven lid observer between screen security and built-in display brightness.
- Verify every lock request, fall back to the system Lock Screen shortcut, and report failure instead of showing a false protected state.

### Fixed

- Keep Codex marked as working when an automatic continuation after compaction starts real reasoning or tool work without another user-prompt hook.

### Distribution

- Publish verified Apple Silicon ZIP releases with SHA-256 checksums from version-matched Git tags.

## 1.5.2 — 2026-09-07

### Fixed

- Bind Claude Code sessions through its per-PID registry when transcripts are closed between writes and several agents share a folder.
- Validate registry process-start times against the kernel to reject stale files after PID reuse.
- Ignore historical work from before a resumed process started, while preserving new task events and completion detection.
- Discover registry changes through file events; status-only updates do not trigger a process scan.

## 1.5.1 — 2026-09-07

### Fixed

- Stale hooks can no longer count a different session just because its agent uses the same folder.
- All explicitly bound transcripts are checked, including older sessions outside the recent-history window and sessions whose project folder was renamed.
- Unrelated transcript events cannot borrow a PID already bound to another log; idle sessions no longer keep the working count and sleep blocker active.

## 1.5.0 — 2026-09-06

### Branding and migration

- Renamed the application, package, binaries and interface to drem.
- Unified the app icon, exported logo and menu symbol around the single star.
- Added one-time settings/recovery migration from Agent Watch and legacy hook compatibility.

### Repository

- Introduced drem branding, Russian and English READMEs and focused guides.
- Added macOS CI, isolated installer tests, issue/PR templates and contributor guidance.
- Included the complete GPLv3 license and preserved upstream attribution.

## 1.4.5 — 2026-09-06

### Fixed

- A disabled blocker always uses the monochrome star.
- An enabled blocker respects the selected icon and color.
- The drem selection uses the same star, not the older eye.
- Agent activity no longer overrides the icon or its render cache.

## Earlier local builds

The project was developed locally before its first Git publication.
Those builds introduced event-driven Codex/Claude monitoring, manual and
agent-driven keep-awake sessions, closed-lid operation and display restoration.
This repository does not invent Git tags or release artifacts for that history.
