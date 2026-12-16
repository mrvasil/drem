<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/hero-dark.webp">
    <img src="assets/hero-light.webp" width="100%" alt="drem on macOS. Codex and its subagent Scout are working on Atlas while Claude Code works on Studio.">
  </picture>
</p>

<p align="center">
  <strong>Mac stays awake while agents work.</strong><br>
  macOS 13+ · Apple Silicon · Russian UI
</p>

<p align="center">
  <a href="https://github.com/mrvasil/drem/releases/latest"><strong>Download ↓</strong></a>
  · <a href="#install">Install</a>
  · <a href="USAGE.md">Guide</a>
  · <a href="../README.md">Русский</a>
</p>

**drem** is a menu bar app that tracks local Claude Code and Codex tasks. It works with Codex in both the CLI and ChatGPT for macOS. If the parent agent finishes first, drem waits for its subagents. An idle terminal can stay open without keeping your Mac awake.

## When can your Mac sleep?

<p align="center">
  <img src="assets/by-task.webp" width="352" alt="Light mode. An active Codex task in Atlas keeps the Mac awake.">
  <img src="assets/with-timer.webp" width="352" alt="Dark mode. The same task is running alongside a manual timer until 1:53.">
  <br><em>macOS 27 · Atlas sample project</em>
</p>

**While agents work.** Enable «Пока работают агенты». The number next to the star
counts working sessions. A gold star means drem is preventing sleep. Hover over a
project for its current activity.

**With a timer.** Drag the slider and release to start a timer. Set it for 6 pm
and your Mac stays awake until 6 even if the agent finishes at 5:40. If the
agent keeps working until 6:20, drem waits until then. The moon cancels only
the timer. Select ∞ to keep the manual session running indefinitely.

**With the lid closed.** Agent mode requests administrator permission once for
closed-lid operation. The lock button enables Away mode («Вне дома»). Close
the lid to lock macOS while agents keep working. Once only the timer remains,
the separate manual lid setting applies.

<details>
<summary><strong>Sleep settings, battery cutoff and keyboard shortcut</strong></summary>

<p align="center">
  <img src="assets/sleep-settings.webp" width="344" alt="Sleep settings, battery cutoff, screen lock and lid options">
  <img src="assets/control-settings.webp" width="344" alt="Right-click behavior, agent refresh and global shortcut settings">
</p>

Open the gear and select «Сон» to let the display turn off or set a battery
cutoff. Under «Управление», refresh the agent list or change the default
shortcut <kbd>⌃</kbd> <kbd>⌥</kbd> <kbd>⌘</kbd> <kbd>K</kbd>.

[All wake modes and priorities (RU) →](USAGE.md)

</details>

> [!CAUTION]
> Keep an awake MacBook on a hard, ventilated surface. Never put it in a bag
> while sleep prevention is active.

## Install

1. Download the Apple Silicon ZIP and `SHA256SUMS.txt` from the [latest release](https://github.com/mrvasil/drem/releases/latest). Run `shasum -a 256 -c SHA256SUMS.txt` in the download folder.
2. Quit any running copy of drem. Unzip the archive and move `drem.app` to `~/Applications`.
3. Run `python3 install-hooks.py` from the extracted folder. Repeat this step when upgrading to [1.7.0](../CHANGELOG.md) to register Claude Code subagent events. Review `/hooks` if Codex asks for approval.
4. Open drem, click the star in the menu bar and enable **«Пока работают агенты»**.

The app uses an ad-hoc signature and has not been notarized by Apple.
If macOS blocks the first launch, verify the source and check Privacy & Security
in System Settings. Leave Gatekeeper enabled.

[Installation and removal (RU)](INSTALLATION.md) · [Troubleshooting (RU)](TROUBLESHOOTING.md)

## How detection works

drem matches agent events with running processes and local logs. Background
tasks with their own sessions count separately. It reads newly appended log
entries and checks known processes and files every 15 seconds. For compatible
Codex CLI daemons, drem also checks session status through a local socket.

**After 15 minutes without confirmed progress**, a session stops preventing sleep.
This can happen during a long, silent command. New activity renews the hold.
Set a timer if you expect a long gap between events.

Local logs can contain prompts and responses. drem processes data on your Mac,
requires no account and sends no data over the network. Keep raw transcripts
out of bug reports.

[Architecture (RU)](ARCHITECTURE.md) · [What drem reads and stores (RU)](PRIVACY.md)

## Build from source

Use Git, Python 3.10+ and the macOS 26 SDK or later. Full Xcode 26+ is recommended for tests.

```sh
git clone https://github.com/mrvasil/drem.git
cd drem
make install
```

`make install` builds the app, installs it in `~/Applications` and registers
lifecycle hooks. The installer backs up configuration files before changing
them. Use `make run` to try the app without modifying agent settings.

<details>
<summary>Checks and packaging</summary>

```sh
make check      # Repository checks and isolated installer tests
make test       # Core self-test and Swift Testing suites
make build      # dist/drem.app
make package    # ZIP, SHA-256 and release notes in dist/release
```

[Contribute](../CONTRIBUTING.md) · [CI builds](https://github.com/mrvasil/drem/actions/workflows/ci.yml)

</details>

---

[Changelog](../CHANGELOG.md) · [Report a bug](https://github.com/mrvasil/drem/issues/new/choose) · [Security](../SECURITY.md) · [GPL-3.0-or-later](../LICENSE)

Keep Awake adapts code from [vorssaint-utils](https://github.com/vorssaint/vorssaint-utils).
[Credits and icon licenses](../THIRD_PARTY_NOTICES.md). Independent project with no affiliation to Apple, OpenAI or Anthropic.
