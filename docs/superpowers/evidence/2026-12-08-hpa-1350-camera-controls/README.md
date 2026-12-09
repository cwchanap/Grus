# HPA-1350 camera controls and 2× closer view — acceptance record

Branch `hpa-1350-camera-controls`, PR https://github.com/cwchanap/Grus/pull/42. Design:
[spec](../../specs/2026-12-05-hpa-1350-camera-controls-design.md),
[plan](../../plans/2026-12-05-hpa-1350-camera-controls.md). No captures or logs are committed; the
final green-run 1920×1080 Board A capture is in the GitHub Actions artifact cited below; the earlier
`e042c21` capture remains attached to Linear issue HPA-1350 as **HPA-1350 opening view — MCP
acceptance Board A at camera size 27, 1920×1080**.

## Historical acceptance on head `e042c21` (docs-only successor to code head `1bc7ecd`)

| Gate | Result | Evidence |
| --- | --- | --- |
| Hosted CI (Rust 1.95.0 lint/build, workspace tests + 90% sim coverage, survival balance, e2e job) | green | https://github.com/cwchanap/Grus/actions/runs/47884737843 |
| Seven Godot smokes, packaged smoke, 200-unit benchmark | markers present, exit 0 | same run, `e2e` job 146863116136 |
| Exported Linux x86_64 process E2E, non-skipped | `test boot_ready_and_fixture_markers ... ok`, `1 passed; 0 ignored` | same job |
| Local, pinned Godot 4.7.1 (`4.7.1.stable.official.a13da4feb`), headless: main, reset, economy, combat lifecycle, underground, shutdown journey | green (`GRUS_GODOT_SMOKE_OK` + `SMOKE_STRUCTURE_AUDIT source_bytes=editor`, `GRUS_SHUTDOWN_QUIT_OK`, …) | controller-run logs in the executing session's plan workspace (not committed) |
| Renderer-backed real-input main smoke, pinned Godot 4.7.1, non-headless Xvfb/llvmpipe | green, exit 0 | final MCP acceptance record below |
| The same renderer-backed run executed through MCP | green, exit 0 | final MCP acceptance record below |
| Whole-branch review | two independent reviewers (GPT-6.2, Claude Opus): spec compliant, merge-ready apart from the formerly open renderer/MCP items | PR body |
| Visual comparison vs Linear boards D and A | pass: the Board A capture at 27 is the 2× closer framing of board D's proposed half; Q/E/Esc badges match board A; west map edge visible in `smoke-map-edge` | same reviewers plus the green-run capture attached to HPA-1350 |

## Final acceptance on post-review head `b2687b2`

`8ca02007ac11273ce1e3acd5be8b0f561a6eb413` (`8ca0200`) is the final production-code commit. `b2687b2484d7e2bef2f51b0f9fda5119fbb33853` (`b2687b2`) is test-only: it removes an obsolete precheck so the existing A/S probe liveness recovery can re-issue a long move when the prior march expires under load. Runtime production files are unchanged. This evidence document is a docs-only successor.

| Gate | Result | Evidence |
| --- | --- | --- |
| Hosted CI on `b2687b2` | green | https://github.com/cwchanap/Grus/actions/runs/48135410209 completed successfully at 2026-12-08T19:05:02Z; `unit-tests`, `rust-build-lint`, `survival-balance` and `e2e` all green |
| CI Godot matrix | green | all seven headless smoke markers, the packaged smoke's `GRUS_GODOT_SMOKE_OK`, and `GRUS_BENCHMARK_200 start_units=200` in the `e2e` logs |
| Exported Linux x86_64 process E2E | non-skipped pass | `test boot_ready_and_fixture_markers ... ok`; `1 passed; 0 failed; 0 ignored`, 17.09 s |
| Local pinned-Godot headless matrix on `b2687b2` | green | Linux aarch64, Godot `4.7.1.stable.official.a13da4feb`; main/reset/economy/combat/wave/defenses/shutdown all exit 0 with their sentinels |
| Underground timing sensitivity | transparent rerun | the first local underground attempt failed its purchase budget at wave elapsed 283.95/300 under host load; an unchanged rerun passed with `GRUS_UNDERGROUND_SMOKE_OK ... margin_s=23.70 elapsed_ms=16161`. No threshold was relaxed |
| Renderer-backed MCP main smoke on `b2687b2` | green, exit 0 | current renderer/MCP record below |
| Visual board evidence | pass | green-run Boards A/B captured at camera size 27 in both 1280×720 and 1920×1080; Board A 1920×1080 was inspected as the 2× closer opening view with the Q/E/Esc badges visible |

The second review batch's intentional exceptions remain explicit: wheel zoom and middle-drag pan keep their legacy every-phase behavior (including behind Start/Result), while WASD/edge pan and the new right-drag gesture remain phase-gated. The press-time right-click scan remains intentional: it is the fix for camera movement retargeting a held click, so its cost cannot be removed without weakening that contract, and an attack whose target disappears before release remains an attack rejection rather than being silently converted into a move.

## Current renderer/MCP acceptance record on `b2687b2`

- Revision verified: `b2687b2484d7e2bef2f51b0f9fda5119fbb33853`; runtime production code identical to `8ca0200` as described above.
- Harness: temporary branch `hpa-1350-renderer-verify-x86` at `cd08123ba5017cbed2ff08b6a895545ad61f77a1`, used only to host `.github/workflows/renderer-acceptance-tmp.yml`. The workflow explicitly checked out `b2687b2` and its first step verified `git rev-parse HEAD` was exactly that commit before building.
- Run: https://github.com/cwchanap/Grus/actions/runs/48205468580, attempt 2, job `renderer-mcp` green. Attempt 1 reached Boards A/B and the structure audit, then hit the one-frame sub-threshold placement-ghost race; attempt 2 was an unchanged rerun and passed. No test or threshold was changed for the rerun.
- Host/runtime: GitHub Actions `ubuntu-latest` x86_64, Xvfb `:99` at 1920×1080, Mesa llvmpipe, pinned Godot `4.7.1.stable.official.a13da4feb`, Rust 1.95.0. The OS pointer was parked at `(960,540)`.
- MCP execution: `@cwchanap/godot-plugin` 0.1.5 over stdio MCP, 32 tools, `run_project` with `projectPath` = the checked-out `godot/` and `scene` = `res://scenes/smoke_test.tscn`; the client validated `MCP_GODOT_VERSION 4.7.1.stable.official.a13da4feb`.
- Exit status/markers: the MCP server logged `Godot process exited with code 0`; the durable log contains `MCP_ACCEPTANCE_PASS`, `MCP_ACCEPTANCE_MARKERS ok=True audit=True exit_line=True exit_zero=True captures=25`, `GRUS_GODOT_SMOKE_OK ... framing=27_wide54_zoomout72 ... cadence=20hz interpolation=worst_excess_0.000 ...`, and `SMOKE_STRUCTURE_AUDIT source_bytes=editor`.
- Cadence line: `GRUS_CADENCE_MOTION frames=14 changes=13 mean_frame_s=0.0717 worst_excess=0.000 max_subtick_step=0.000 worst_snap_step=0.000`.
- Captures: 25 images, including `hpa-1349-board-a-root-1280x720.png`, `hpa-1349-board-a-root-1920x1080.png` (sha256 `065fe2ef60d55410058b00bc8713b3d90f0309aa571f9b0cd9341d2ebb4f70cf`), `hpa-1349-board-b-defense-armed-1280x720.png`, `hpa-1349-board-b-defense-armed-1920x1080.png`, the command-tile, framing, map-edge, construction, overlap and gate captures, and the intro/story captures. Artifact: `hpa-1350-renderer-mcp-acceptance` id `16237952908` from the run above.

## Historical x86_64 renderer/MCP acceptance record on `e042c21`

- Revision: `e042c210af9f3bb7a0cd402be434e55432eabdc8` (`e042c21`). The runtime code is unchanged
  from `1bc7ecd94056142f6c3eccb0e01fa7d305539c06`; `e042c21` adds this evidence document only.
- Host: Linux x86_64, 8 logical CPUs, no co-tenant load; Xvfb `:99` at 1920×1080, Mesa llvmpipe
  (`OpenGL API 4.5 ... Compatibility ... llvmpipe`). Rust `1.95.0 (59807616e 2026-04-14)`.
- Engine: `Godot Engine v4.7.1.stable.official.a13da4feb` (the pinned binary, not the 4.7.2 Mono
  launcher used by the earlier failed attempts).
- Build/setup: `cargo build -p grus-godot --locked`; `target/debug/libgrus_godot.so` staged to
  `godot/bin/libgrus_godot.so`; pinned `Godot_v4.7.1-stable_linux.x86_64 --headless --path godot
  --import` completed with exit 0.
- MCP execution: `@cwchanap/godot-plugin` 0.1.5 over stdio MCP, tool `run_project` with
  `projectPath = /home/ubuntu/repos/Grus/godot` and `scene = res://scenes/smoke_test.tscn`.
  The MCP server's environment set `GODOT_PATH` to the pinned 4.7.1 binary,
  `GRUS_CAPTURE_DIR=/home/ubuntu/acceptance-hpa-1350/captures`, `LIBGL_ALWAYS_SOFTWARE=1`, and
  `DISPLAY=:99`; the OS pointer was parked at `(960,540)` before launch. The plugin launched Godot in
  its normal `-d --path ... res://scenes/smoke_test.tscn` mode.
- Exit status: the MCP server logged `Godot process exited with code 0`.
- Required markers: `GRUS_GODOT_SMOKE_OK ... framing=27_wide54_zoomout72 ... cadence=20hz
  interpolation=worst_excess_0.000 ...` and `SMOKE_STRUCTURE_AUDIT source_bytes=editor` are both in
  Godot's file log and in the MCP server's streamed `[Godot stdout]` debug output. The known plugin
  behavior still applies: after process exit `get_debug_output` discards the finished process's
  buffer, so the file log/streamed MCP debug output is the durable record.
- Cadence line: `GRUS_CADENCE_MOTION frames=12 changes=11 mean_frame_s=0.0897 worst_excess=0.000
  max_subtick_step=0.000 worst_snap_step=0.000`.
- Capture dimensions: `hpa-1349-board-a-root-1280x720.png` 1280×720,
  `hpa-1349-board-a-root-1920x1080.png` 1920×1080 (sha256
  `91ad7b08c9db340edceeebf1144c0ec4ca8a38f17b812dd06c3bf3b0c7317609`),
  `hpa-1349-board-b-defense-armed-1280x720.png` 1280×720,
  `hpa-1349-board-b-defense-armed-1920x1080.png` 1920×1080, plus the expected command-tile,
  framing, map-edge, construction, overlap and gate captures at 1280×720.
- Board evidence: the green-run 1920×1080 Board A image is attached to Linear HPA-1350 under the
  title above.

## Earlier environment-bound attempts (superseded)

On the earlier shared executing host (4 cores, co-tenant load 19–29 from other sessions'
headless-browser suites, llvmpipe at ≈1 fps) 13 pinned-CLI attempts and 5 MCP-launched attempts all
reached the live gameplay legs — and every capture checkpoint (Boards A and B at camera size 27,
1280×720 and 1920×1080) — then failed only on unchanged, frame-rate-bound guards: the 20 Hz cadence
guard, an interpolation-settle guard, a near-core pick settle, or a hover-target race. None of those
thresholds was relaxed. The first quiet-host MCP attempt on this machine reached the same guard at
a marginal `worst_snap_step=0.301`; the green run above then passed the unchanged guard with exit 0.

## Reproduction recipe

Host: Linux desktop target (a virtual display is fine) that can sustain the run for ~7 minutes
without starving the renderer. A software renderer is fine when the machine is otherwise idle.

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
  then `run_project` with `projectPath` = this repository's `godot/` and
  `scene` = `res://scenes/smoke_test.tscn`. `DISPLAY` is inherited by the server.
  This MCP build discards a finished process's buffered output (`get_debug_output` reports
  "No active Godot process" after exit): read Godot's file log at
  `~/.local/share/godot/app_userdata/Grus/logs/godot.log` after the run, or poll the debug output
  while it runs.

## Pitfalls

- `godot` on `PATH` may not be the pinned build; always invoke the pinned binary by path.
- On ARM64 Linux `--import` rewrites `godot/assets/structures/structure_albedo.png.import` and
  `godot/assets/winter/snow_albedo.png.import` (s3tc → etc2). Leave them rewritten while running
  (textures fail to load otherwise) and `git restore` them before committing; never commit them.
- Host-load flakes on timing guards may be re-run, never relaxed. The underground journey's 300 s
  preparation guard is the most load-sensitive.
- The main smoke's opt-in captures only run with `GRUS_CAPTURE_DIR` set and a non-headless display.

## Follow-ups found by the final review

- AZERTY-style layouts: addressed and covered on the final head. `Q`/`E` read the same physical
  key space as WASD panning, the shared HUD/smoke key-hint helper validates every Q/E/W/A/S/D
  label as exactly one character with an all-or-nothing QWERTY fallback, and the main smoke proves
  that logical `Q` at the physical `A` position does not arm attack-move. Real non-QWERTY hardware
  was not manually tested; the layout behavior is covered through injected labels/events.
- `benchmark_200` now pins the inherited camera back to legacy size 54 before sampling, preserving the
  README baseline comparability while the player-facing match opens at 27.
- Canceling an armed placement leaves the stale `Placing …` status line (`_cancel_placement()` writes
  no status); pre-existing, more visible now that the map-edge capture follows the Board B cancel.
