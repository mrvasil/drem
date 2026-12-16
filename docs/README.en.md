<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/hero-dark.svg">
    <img src="assets/hero-light.svg" alt="drem — Let agents work. Let your Mac rest." width="100%">
  </picture>
</p>

<p align="center"><strong>Keep your Mac awake while your coding agents work.</strong></p>
<p align="center"><a href="../README.md">Русский</a> · English</p>

**drem** is a native macOS menu-bar app that tracks active Codex and Claude Code
tasks. Version [1.7.0](../CHANGELOG.md) tracks local Codex sessions in ChatGPT
for macOS and the CLI, including background tasks and subagents. An idle
terminal does not keep the Mac awake.

SwiftUI and AppKit. No account, cloud backend, telemetry, or third-party Swift
package dependencies.

The application UI is currently in Russian. Upgrading from Agent Watch imports
sleep and recovery preferences without deleting the old settings.
The installer replaces old hooks while preserving unrelated handlers.

<p align="center">
  <img src="assets/active-agents.png" alt="drem menu showing Codex, Claude Code and the sleep controls" width="360">
  <br><sub>The macOS 27 panel with sample local sessions.</sub>
</p>

## What it does

- Distinguishes working, waiting and offline agents.
- Prevents sleep while at least one agent is working, including with the lid
  closed after a one-time administrator setup.
- Adds an independent Away mode that opens the real macOS login screen on lid
  close while active agents continue behind it.
- Dims only the built-in display when the lid closes during an active agent
  session, then restores its previous brightness on opening.
- Supports manual sessions, timers, battery cutoffs and a global shortcut.
- Uses one static star: yellow while preventing sleep, system color when off or
  paused. The panel lists active projects, identifies subagents and shows
  the current wake reason or timer deadline.

When the last task finishes, an active manual session can still keep the
Mac awake according to your lid and lock preferences. Once all wake reasons
end, macOS resumes its normal sleep policy. Other apps may still hold assertions.

## Build and install

Ready-made releases target **Apple Silicon**. Download the ZIP and checksum from
the [latest release](https://github.com/mrvasil/drem/releases/latest), move
`drem.app` to `~/Applications` and follow the bundled `README.txt`.
The ad-hoc signature may require **Control-click → Open** on first launch; do not
disable Gatekeeper globally.

Upgrading to 1.7.0? Run `python3 install-hooks.py` from the extracted folder
to register the new Claude Code subagent hooks.

The app targets macOS 13+. Building requires Git, Python 3.10+ and the macOS 26
SDK or later. Use full Xcode 26 or later for tests.

```sh
xcode-select --install
git clone https://github.com/mrvasil/drem.git
cd drem
make install
```

For a private repository, authenticate Git first or use
`gh repo clone mrvasil/drem`.

This installs `~/Applications/drem.app` and adds lifecycle hooks to the
Codex and Claude Code configuration, preserving unrelated hooks and creating
backups. Review Codex hooks through `/hooks` if your version requests approval.

```sh
make run     # Build and launch without installing hooks
make check   # Repository checks and isolated installer tests
make test    # Core and Swift Testing suites
make build   # dist/drem.app
make package # verified Apple Silicon ZIP and SHA-256 checksum
```

Published artifacts target Apple Silicon only. Local and CI builds are ad-hoc
signed, not notarized Developer ID releases.

## Set it and leave it

Enable **«Пока работают агенты»** (while agents work) in the panel.
This enables agent-controlled closed-lid operation and may request an
administrator password on first setup.

Moving the slider starts a manual timer on release. When both modes are on,
the Mac stays awake until the timer expires and the last agent finishes.
The moon cancels only the manual timer. Infinity keeps the manual session on
until you stop it. Battery protection and manual lid and lock preferences
still apply. Agent mode takes priority over power and display automation.

Enable **«Вне дома»** before leaving. It does not own a sleep assertion: with no
active task or timer the locked Mac follows normal sleep policy. With an active task the
system stays awake, while the locked display is allowed to turn off. A failed
lock request is reported instead of being presented as protected.

> [!CAUTION]
> Keep an awake, closed laptop on a hard, ventilated surface, never in a bag.
> A separate guard restores the system-wide lid override after a normal quit,
> force-quit, or app crash. If both processes are killed at once, the persisted
> recovery flag is checked on the next launch. Brightness control uses
> dynamically loaded DisplayServices interfaces and is hardware/OS-dependent.

## How it stays quiet

Lifecycle hooks and filesystem events drive updates. Known logs are read
incrementally. A 15-second watchdog checks known PIDs and appended transcript
bytes; a full reconciliation runs at startup, on recovery/manual refresh and
every five minutes. No full-system one-second polling loop or animated panels.
A session stops preventing sleep after 15 minutes without semantic progress,
including a long silent model response or command; fresh work renews it.

Codex `/goal` state is read locally from `~/.codex/goals_1.sqlite`. An active
goal keeps its bound live session working across automatic turn boundaries;
paused, blocked, limited and completed goals do not. SQLite/WAL filesystem
events drive updates without another polling loop, and drem never selects the
goal objective text.

Session identity takes precedence over process presence. Detection depends on
agent event formats; this is a local observer, not an official provider status API.

## Documentation

- [Installation and removal](INSTALLATION.md)
- [Modes and priorities](USAGE.md)
- [Architecture](ARCHITECTURE.md)
- [Privacy](PRIVACY.md)
- [Troubleshooting and recovery](TROUBLESHOOTING.md)
- [Contributing](../CONTRIBUTING.md) and [changelog](../CHANGELOG.md)

Detailed guides are currently in Russian. Bug reports and contributions are
welcome in Russian or English.

## License

[GPL-3.0-or-later](../LICENSE). Keep Awake includes code adapted from
[vorssaint-utils](https://github.com/vorssaint/vorssaint-utils);
see [third-party notices](../THIRD_PARTY_NOTICES.md).

Independent project. Not affiliated with Apple, OpenAI or Anthropic.
