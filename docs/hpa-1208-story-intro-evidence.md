# HPA-1208 — story intro before Start: capture evidence

> **Superseded 2026-11-29:** the intro now plays after START on every new game instead of once before the Start screen, and the `intro_seen` flag is gone. The frames below still show the intro itself; the launch notes about the first launch and `intro_seen` describe the earlier behaviour.

**Date:** 2026-11-27; background motion, the Japanese voice-over and the video clips on panels 1 to 4 added 2026-11-28 · **Renderer:** pinned Godot 4.7.1, `--rendering-method gl_compatibility` under Xvfb (software GL), real game scene with the full HUD, 1280×720.

Every image is a real frame of the launched game. Since the intro and Start now move, the frames come from Godot Movie Maker recordings (`--write-movie`, `--fixed-fps 30`, 1280×720) of `main.tscn` against a fresh Godot user data folder: the first launch plays the intro by itself (43 s recorded, with the voice-over), and a second launch against the same folder goes straight to Start (13 s recorded). Panel frames are taken 2 s into the panel, once the crossfade and caption have finished. Images are JPEG copies of the PNG frames.

## Against the mockup

Left: the approved mockup boards. Right: the game. The mockup's panel art was a stand-in crop of the Start key art; the game shows a frame of the panel 2 video clip and the painted HPA-1210 panel 5.

![](superpowers/evidence/hpa-1208/compare-mockup.jpg)

## Frames

| What | Frame |
| --- | --- |
| Mid panel (2 of 5, a video clip): caption, progress diamonds (first done, second lit), SKIP with the Esc key chip, "continue" hint. | ![](superpowers/evidence/hpa-1208/intro-panel-2.jpg) |
| Last panel (5 of 5): the long caption wraps to two lines, every diamond before it is filled, and the hint says "begin". | ![](superpowers/evidence/hpa-1208/intro-panel-5.jpg) |
| Start after the intro, with the new STORY button under START. | ![](superpowers/evidence/hpa-1208/start-story.jpg) |
| First launch (fresh user folder), 15 s after boot: the intro played by itself and has moved on to panel 3 on its own. `intro_seen` now exists. | ![](superpowers/evidence/hpa-1208/first-launch.jpg) |

A second launch against the same user folder went straight to Start (the Start frame above comes from that launch). A launch with `BEVY_E2E=1` and a fresh user folder showed Start and wrote no `intro_seen`. The exported debug build (the one the bevy-e2e test runs) also played the intro on its first launch.

## Motion

Panels 1 to 4 are video clips the owner generated in Google Flow from the painted panels and the Start key art (`godot/assets/ui/frostline/intro/video/`, notes in the README there). Each plays from its start when its panel shows, on a hidden `VideoStreamPlayer` whose frames the panel's art layer displays, so the crossfades work as before. The code drift holds still at 1.04× under a clip, because the clip has its own camera move. Panel 5 and Start keep the code drift.

Nine frames from the same recordings, read left to right. Row 1: panel 1's clip fading in from black at 0.5 s, the same clip at 6.6 s, and the 1-second crossfade into panel 4 at 21.1 s (panel 3's dark city still showing through). Row 2: panel 3 at 15 s (its lights going out), panel 4 at 25 s (the clip pushing in on the Research Center), and the crossfade into panel 5 at 27.6 s. Row 3: Start at 1 s, 6 s and 12 s; the key art pushes in slowly over 20 s and glides back, under the same snow and fog. Panel 5 drifts from 1.04× to 1.16× zoom with a 3.5% pan; Start drifts from 1.02× to 1.10× with a 2.5% pan. Snow is two seeded layers (110 small, slow, faint far flakes and 36 large, fast, bright near flakes that drift further sideways); the fog is a low band of scrolling noise in a shader. The drift, snow and fog run on unscaled process time, so the smokes' raised `Engine.time_scale` does not speed them up. Under Movie Maker the clips keep real speed: recorded frames of panel 3 match the source clip at 1, 3, 5 and 7 s as its lights go out.

![](superpowers/evidence/hpa-1208/motion-frames.jpg)

## Voice-over

Each panel plays one Japanese line by the ElevenLabs voice "ryo kazuma" (`godot/assets/audio/voice/intro_ja/`, provenance in `godot/assets/audio/README.md`); the captions stay English until the game is localised. A line starts 0.5 s into its panel, as the crossfade passes halfway, and panels 1 to 4 hold for 7, 6, 7.5 and 6.5 s so each line ends before the next panel; the last panel waits. A click, Space or Enter moves on early and cuts the line, and closing the intro silences it.

Below is the recorded game audio of the first-launch recording (winter wind plus voice), against the panel changes read from the lit progress diamond in the same frames. Each line sits inside its own panel and ends before the next one starts. The lines were levelled to -21 LUFS so no panel is louder than the others.

![](superpowers/evidence/hpa-1208/voice-timeline.jpg)

## What the smokes assert

`smoke_test` drives the intro on the real Start screen before the match starts: the scene does not auto-play it (the smoke instances `main.tscn` under its own root); STORY sits under START, on screen and clear of the controls strip; STORY opens panel 1 and starts the winter wind loop; Tab does not reach the Underground drawer; click, Space, click, Space walk panels 2 to 5 with the right caption, the right playing clip on panels 1 to 4 (shown on the art layer) and the painted art on panel 5, and the "begin" hint only on the last; each panel holds its own voice line and plays it; the last click lands on Start and stops the wind, the voice and both video players; STORY replays from panel 1 and Esc lands on Start; STORY again and SKIP lands on a silent Start; `Space` on Start then does not replay the intro, because STORY holds no keyboard focus; the Start key art is drifting (zoomed past 1× and changing over half a second) under a visible snow and fog layer that ignores the mouse; and no intro click changed the world selection. The other six smokes run unchanged. `shutdown_quit_test` has a `close_intro` leg (also run by `scripts/shutdown_audio_runner_test.sh`): it opens STORY, waits until the voice line and the clip are both playing, sends the real window-close notification, and asserts in the same frame that the intro is hidden and no longer processing, the voice and both clip players are stopped and unloaded, and neither STORY nor `_play_intro` can reopen it while the quit is pending.
