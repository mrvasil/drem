# Third-party notices

The Keep Awake implementation in drem is adapted from
[vorssaint-utils](https://github.com/vorssaint/vorssaint-utils) at revision
`91dfe3f132e6a69d32644c10414f454ddbc3b684`.

The adapted source is licensed under GNU GPL version 3 or later and retains its
SPDX and copyright notices. The full license text is included in [LICENSE](LICENSE)
and at
<https://www.gnu.org/licenses/gpl-3.0.txt>.

The port adapts the original Keep Awake preferences, policies, system assertions,
clamshell permission handling, timers and shortcuts to this standalone application.
Local changes add agent-driven ownership, asynchronous recovery, isolated tests
and built-in display brightness restoration. This is a modified distribution,
not the upstream application.

## Agent icons

The Codex and Claude Code marks in `Sources/Drem/Agents` are rasterized from
`codex.svg` and `claudecode-color.svg` in
[Lobe Icons](https://github.com/lobehub/lobe-icons), package
`@lobehub/icons-static-svg` version 1.107.0. The
[MIT license](Sources/Drem/Agents/LICENSE.txt) is included with the images.
Trademarks belong to their respective owners.
