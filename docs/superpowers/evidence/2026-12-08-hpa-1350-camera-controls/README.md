# HPA-1350 camera controls and 2× closer view — acceptance record and remaining-gate handoff

Branch `hpa-1350-camera-controls`, PR https://github.com/cwchanap/Grus/pull/42 (kept draft until the
two open items below are recorded). Design: [spec](../../specs/2026-12-05-hpa-1350-camera-controls-design.md),
[plan](../../plans/2026-12-05-hpa-1350-camera-controls.md). No captures or logs are committed; the
1920×1080 Board A capture at camera size 27 is attached to Linear issue HPA-1350 as linked evidence.

## Passed on the final code head `1bc7ecd`

| Gate | Result | Evidence |
| --- | --- | --- |
| Hosted CI (Rust 1.95.0 lint/build, workspace tests + 90% sim coverage, survival balance, e2e job) | green | https://github.com/cwchanap/Grus/actions/runs/47884737843 |
| Seven Godot smokes, packaged smoke, 200-unit benchmark | markers present, exit 0 | same run, `e2e` job 146863116136 |
| Exported Linux x86_64 process E2E, non-skipped | `test boot_ready_and_fixture_markers ... ok`, `1 passed; 0 ignored` | same job |
| Local, pinned Godot 4.7.1 (`4.7.1.stable.official.a13da4feb`), headless: main, reset, economy, combat lifecycle, underground, shutdown journey | green (`GRUS_GODOT_SMOKE_OK` + `SMOKE_STRUCTURE_AUDIT source_bytes=editor`, `GRUS_SHUTDOWN_QUIT_OK`, …) | controller-run logs in the executing session's plan workspace (not committed) |
| Wave and defenses journeys | green in CI on this head; on the shared executing host they flake on their box-select/settle timing guards under co-tenant load 18–28 | CI log |
| Whole-branch review | two independent reviewers (GPT-6.2, Claude Opus): spec compliant, merge-ready apart from the items below | PR body |
| Visual comparison vs Linear boards D and A | pass: the Board A capture at 27 is the 2× closer framing of board D's proposed half; Q/E/Esc badges match board A; west map edge visible in `smoke-map-edge` | same reviewers |

## Open — environment-bound, not code defects

Both remaining items need one renderer-backed run of the real-input main smoke
(`res://scenes/smoke_test.tscn`) on a quiet machine. On the shared executing host
(4 cores, co-tenant load 19–29 from other sessions' headless-browser suites, llvmpipe at ≈1 fps)
13 pinned-CLI attempts and 5 MCP-launched attempts all reached the live gameplay legs — and every
capture checkpoint (Boards A and B at camera size 27, 1280×720 and 1920×1080) — then failed only on
unchanged, frame-rate-bound guards: the 20 Hz cadence guard
(`authoritative simulation is not running near 20 Hz: speed-6 unit moved 2.13–2.40 units in one second`),
an interpolation-settle guard, a near-core pick settle, or a hover-target race. None of those
thresholds was relaxed.

1. **Renderer-backed run on pinned Godot 4.7.1, with captures, green.**
2. **That run executed or driven through an MCP.** The installed Godot MCP
   (`@cwchanap/godot-plugin` 0.1.5) launches with Godot **4.7.2.stable.mono** — not the pinned
   engine — and cannot set `GRUS_CAPTURE_DIR`; its five launches on `1bc7ecd` are recorded in
   Godot's own file log (`~/.local/share/godot/app_userdata/Grus/logs/`, banner
   `Godot Engine v4.7.2.stable.mono`, no `GRUS_GODOT_SMOKE_OK`; one log is attached to HPA-1350).

## Recipe for the remaining gate

Host: Linux desktop target (a virtual display is fine) that can sustain the run for ~7 minutes
without starving the renderer — the smoke's cadence guard needs the simulation to keep 20 fixed
ticks per wall-second, which fails below ≈3 rendered frames per second under Godot's 8-step
physics catch-up cap. A software renderer is fine when the machine is otherwise idle.

```bash
cargo build -p grus-godot --locked
mkdir -p godot/bin && cp target/debug/libgrus_godot.so godot/bin/libgrus_godot.so
GODOT=/path/to/Godot_v4.7.1-stable_<platform>      # must print 4.7.1.stable.*
"$GODOT" --headless --path godot --import
# park the OS pointer inside the 1280x720 window before launching (a live-cursor probe reads it):
#   xdotool mousemove 960 540        (on Xvfb: DISPLAY=:99 xdotool mousemove 960 540)
GRUS_CAPTURE_DIR=/absolute/path/to/captures LIBGL_ALWAYS_SOFTWARE=1 \
  "$GODOT" --path godot --rendering-method gl_compatibility res://scenes/smoke_test.tscn
```

Green means exit 0 plus `GRUS_GODOT_SMOKE_OK` and `SMOKE_STRUCTURE_AUDIT source_bytes=editor` in the
output. The capture directory then holds `hpa-1349-board-a-root-{1280x720,1920x1080}.png` (root row,
nothing selected, camera size 27 — the evidence image), `hpa-1349-board-b-defense-armed-*.png`,
`command-tiles-*.png`, `framing-default.png`, `framing-zoomout.png` (72), `smoke-map-edge.png` (54),
among others; `HPA1349_BOARD_A/B` stdout lines state the camera size each board was captured at.

MCP execution — either:

- any MCP that can run the command above with its environment (a terminal/shell MCP), or
- the Godot MCP with a server entry whose environment names the pinned binary, e.g. a project
  `.mcp.json` (needs project trust and per-server approval in an interactive session):
  `{"mcpServers":{"godot-pinned":{"command":"npx","args":["-y","@cwchanap/godot-plugin@latest"],"env":{"GODOT_PATH":"/path/to/Godot_v4.7.1-stable_<platform>","GRUS_CAPTURE_DIR":"/absolute/path/to/captures","LIBGL_ALWAYS_SOFTWARE":"1"}}}}`,
  then `godot_run_project` with `projectPath` = this repository's `godot/` and
  `scene` = `res://scenes/smoke_test.tscn`. `DISPLAY` is inherited by the server.
  This MCP build discards a finished process's output (`godot_get_debug_output` reports
  "No active Godot process" after exit and streams nothing before it): read Godot's file log at
  `~/.local/share/godot/app_userdata/Grus/logs/godot.log` after the run, or poll the debug output
  while it runs.

To record: revision, engine build string, exact command or MCP invocation, exit status, both
markers, capture dimensions, and where the Board A image is attached (PR or Linear — not the
repository). Then tick the two open checkboxes in the PR body and mark the PR ready for review.

## Pitfalls

- `godot` on `PATH` may not be the pinned build; always invoke the pinned binary by path.
- On ARM64 Linux `--import` rewrites `godot/assets/structures/structure_albedo.png.import` and
  `godot/assets/winter/snow_albedo.png.import` (s3tc → etc2). Leave them rewritten while running
  (textures fail to load otherwise) and `git restore` them before committing; never commit them.
- Host-load flakes on timing guards may be re-run, never relaxed. The underground journey's 300 s
  preparation guard is the most load-sensitive.
- The main smoke's opt-in captures only run with `GRUS_CAPTURE_DIR` set and a non-headless display.

## Follow-ups found by the final review (out of scope here)

- AZERTY-style layouts: pan polls the physical W/A/S/D positions while `Q`/`E` use the logical
  keycode, so logical `Q` (physical `A`) arms attack-move and pans left while held.
- `benchmark_200` instances `main.tscn`, so the benchmark now opens at camera size 27; the README
  frame-time table needs a new baseline or an explicit wheel to 54.
- Canceling an armed placement leaves the stale `Placing …` status line (`_cancel_placement()` writes
  no status); pre-existing, more visible now that the map-edge capture follows the Board B cancel.
