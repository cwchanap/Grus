# HPA-269 pilot sound effects

These three local pilot takes were generated on 2026-11-08 with the ElevenLabs
Sound Effects API, model `eleven_text_to_sound_v3`, prompt influence 0.4, and
MP3 source output. Each was the first and only take. The approved OGG, when
selected after listening, is the asset of record; generation is not deterministic.

| Asset | Prompt | Duration | Loop | Cost |
| --- | --- | --- | --- | --- |
| `combat/gun_turret_fire.ogg` | Single automated gun turret firing one dry, sharp mechanical shot, metallic snap with a short low punch and quick decay, no speech or music. | 1 s | false | 10 credits |
| `combat/swarmer_death.ogg` | A small alien creature dying: a brief high-pitched chittering screech followed by a quick soft chitinous collapse, no speech or music. | 1 s | false | 10 credits |
| `ambience/winter_wind_loop.ogg` | Steady quiet winter wind across a frozen barren plain, soft airy gusts, distant cold atmosphere, no voices, animals, music, or abrupt events. | 20 s | true | 200 credits |

Each source was converted without trimming, fades, or loudness changes, using
FFmpeg's native Vorbis encoder (this installation does not include libvorbis):

```sh
ffmpeg -i INPUT.mp3 -c:a vorbis -strict experimental -q:a 4 OUTPUT.ogg
```

The wind was generated with loop enabled; its seam and the in-game mix still
require listening. ElevenLabs' [Sound Effects terms](https://elevenlabs.io/creative-terms)
restrict making outputs available as isolated audio files; the owner confirmed
on 2026-11-28 that their ElevenLabs rights cover shipping these files in the
game and the repository.

# HPA-1353 combat, wave and outcome sound effects

These 15 cues were generated on 2026-12-13 with ElevenLabs Sound Effects,
model `eleven_text_to_sound_v3`, prompt influence 0.4, loop off, MP3 source.
Each cue has two takes (A and B) and the table names the one that was kept.
The Cost column is the credit figure the flow reported per take. The column
sums to 38.8 credits for the 15 kept takes, so the 30 takes cost about 78
credits if the other take of each cue cost the same. The run was estimated at
255 credits before it started, and the amount actually charged was not checked.
Prompts name one event, a material and a texture, and ask for no speech. The
effects also ask for no music; the Wave Horn asks for no melody.

The owner asked Claude to choose, and Claude cannot listen, so the takes were
chosen from measurements of the MP3s: no clipping and no DC offset, enough level, and the
spectrum and decay the cue needs (for example a brief Flame Tower burst
rather than a sustained one, a bright two-ping Freeze alarm, a low Behemoth
boom, a Defeat tone that falls, a Wave Horn with a clear low pitch, and a
Behemoth death that lasts longer than the Brute death). None of this replaces
listening. To swap a take, convert the other one, re-add it with `dvc add`,
run `dvc push` for that file before pushing the Git commit (otherwise CI and
fresh clones cannot restore it), and update the Take column above.
Both MP3 takes of every cue are in the ElevenLabs flow `olHAWxJRJTE2sEutlevn`
(its nodes are named after the files) and were also saved outside the repo.

| Asset | Prompt | Duration | Loop | Cost | Take |
| --- | --- | --- | --- | --- | --- |
| `combat/guard_attack.ogg` | Heavy close-combat swing of a blunt weapon: a short whoosh then a solid, meaty impact on armor, quick decay, no speech or music. | 1 s | false | 1.7 credits | B |
| `combat/rifleman_shot.ogg` | Single tight rifle crack, sharp dry report with a brief snap and very short decay, outdoors in cold air, no speech or music. | 1 s | false | 1.7 credits | A |
| `combat/flame_tower_fire.ogg` | Brief flamethrower ignition whoosh, a short burst of roaring fire with a soft pop at the start and a quick fade, no speech or music. | 1.5 s | false | 2.5 credits | B |
| `combat/crystal_lance_fire.ogg` | A charged crystalline energy strike: a quick bright glassy chime rising into a sharp icy zap, short and clean, no speech or music. | 1.5 s | false | 2.5 credits | A |
| `combat/swarmer_attack.ogg` | A small alien insect creature making a fast chittering scrape and a quick bite, high-pitched and tiny, very short, no speech or music. | 0.8 s | false | 1.3 credits | A |
| `combat/spitter_attack.ogg` | An alien creature spitting acid: a wet gurgle followed by a sharp sizzling splatter, short, no speech or music. | 1 s | false | 1.7 credits | B |
| `combat/brute_attack.ogg` | A massive alien brute slamming a fist down: deep crushing impact with a heavy low thud and a short rumble, no speech or music. | 1.2 s | false | 2.0 credits | B |
| `combat/behemoth_attack.ogg` | A colossal alien behemoth striking the ground: a massive low-frequency boom with a deep sub bass thump and rumbling decay, no speech or music. | 1.5 s | false | 2.5 credits | A |
| `combat/spitter_death.ogg` | A small alien spitter dying: a short wet gurgling squelch dissolving into a fizzing hiss, no speech or music. | 1.2 s | false | 2.0 credits | B, +10 dB |
| `combat/brute_death.ogg` | A large alien brute collapsing: a deep guttural groan followed by a heavy body thud on frozen ground, clearly bigger than a small creature, no speech or music. | 1.5 s | false | 2.5 credits | A |
| `combat/behemoth_death.ogg` | A giant boss-scale alien behemoth dying: a long deep bellowing groan falling in pitch, then a ground-shaking collapse with a low rumbling aftershock, no speech or music. | 2.5 s | false | 4.2 credits | B |
| `alerts/wave_horn.ogg` | A single deep warning horn blast, a brass signal horn sounding an alarm across a cold open city, one long note with a short echo, no speech and no melody. | 2 s | false | 3.3 credits | A |
| `alerts/freeze_warning.ogg` | A short icy alarm: two quick cold bell-like pings with a brittle frosty crackle, urgent warning tone, no speech or music. | 1.5 s | false | 2.5 credits | A, high-pass 100 Hz |
| `alerts/victory.ogg` | A short triumphant victory stinger: a brief rising brass and bell fanfare of two or three notes ending on a bright resolved chord, positive and concise, no speech. | 2.5 s | false | 4.2 credits | A |
| `alerts/defeat.ogg` | A short dark defeat stinger: a low somber descending brass tone ending on a hollow dissonant boom, grim and concise, no speech. | 2.5 s | false | 4.2 credits | A |

Every cue was converted without trimming, fades or loudness changes, using the
same encoder command as the pilot, with two exceptions. Both Spitter death
takes were very quiet (about -35 LUFS), so the kept take got one +10 dB gain
(about -25 LUFS, true peak -9 dBFS). The kept Freeze warning take had a
sub-bass rumble (29% of its energy below 60 Hz), so it got a 100 Hz high-pass
filter, which leaves the icy pings untouched. Other level differences between
cues are left for the per-cue `volume_db` in the game.

```sh
ffmpeg -i INPUT.mp3 -c:a vorbis -strict experimental -q:a 4 OUTPUT.ogg
ffmpeg -i INPUT.mp3 -af volume=10dB -c:a vorbis -strict experimental -q:a 4 OUTPUT.ogg     # spitter_death only
ffmpeg -i INPUT.mp3 -af highpass=f=100 -c:a vorbis -strict experimental -q:a 4 OUTPUT.ogg  # freeze_warning only
```

The Behemoth attack is almost pure sub-bass (after its first quarter second,
99% of its energy is below 60 Hz) and the Behemoth death keeps much of its
weight in the low end, so both may be hard to hear on laptop speakers. Check
them on speakers and headphones in game, Behemoth attack first. Its other
take is no better (97.9% of its energy below 60 Hz after the first quarter
second), so if it drops out on laptop speakers a take swap will not fix it;
it needs a mid-bass layer or a regenerated take. The owner confirmed on 2026-11-28
that their ElevenLabs rights cover shipping these files in the game and the
repository.

# HPA-1208 intro voice-over

The five story-intro lines in `voice/intro_ja/` were generated on 2026-11-28
with ElevenLabs text to speech, model `eleven_v4`, voice "ryo kazuma"
(`jyogAI7BN5DyoykAgSk6`), chosen by the owner from two takes per line. They are
Japanese while the on-screen captions stay English; localisation is a later task.

| Asset | Script | Duration |
| --- | --- | --- |
| `voice/intro_ja/line_1.ogg` | [dramatically] 空は……灰色に閉ざされ、[pause] 冬は、終わらなくなった。 | 5.4 s |
| `voice/intro_ja/line_2.ogg` | [ominous] そして……[pause] 奴らが、雪とともに降りてきた。 | 4.8 s |
| `voice/intro_ja/line_3.ogg` | [sorrowful] ひとつ……またひとつと。[pause] 都市は、沈黙していった。 | 6.2 s |
| `voice/intro_ja/line_4.ogg` | [dramatically] グルス。[pause] 今も火を灯し続ける……[resolute] 最後の都市。 | 5.2 s |
| `voice/intro_ja/line_5.ogg` | [grave] その研究センターでは……奴らを滅ぼす、唯一の兵器が造られている。[pause] [commanding] 城壁を守れ。[short pause] 火を絶やすな。[short pause] [intense] 時間を……稼げ。 | 11.3 s |

The takes are mono MP3s. Each was converted without trimming or fades, with a
single gain (+0.8, +1.8, +3.8, -1.4 and -3.0 dB) that brings every line to
-21 LUFS, and upmixed to stereo because the native Vorbis encoder needs two
channels:

```sh
ffmpeg -i INPUT.mp3 -af volume=GAINdB -ac 2 -c:a vorbis -strict experimental -q:a 4 OUTPUT.ogg
```

The owner confirmed on 2026-11-28 that their ElevenLabs rights cover shipping
these lines in the game.

The intro's video clips (panels 1 to 4) are in
`godot/assets/ui/frostline/intro/video/`; their notes are in the README there.

# HPA-1106 prep and wave music loops

These two instrumental loops were generated on 2026-12-20 with ElevenLabs Music,
model `eleven_music_v2_5`, instrumental on, MP3 source (48 kHz stereo). Each track
has one take: the owner asked for one take per track to save credits, so the pick
the ticket describes was not made between takes. The takes are in the ElevenLabs
flow `NiHwr81GxvdNeVLCDvBv` (nodes are named after the files). Cost is the credit
figure the flow reported for each take.

| Asset | Prompt | Duration | Loop | Cost | Take |
| --- | --- | --- | --- | --- | --- |
| `music/prep_theme_loop.ogg` | Sparse, cold, lonely ambient cinematic score with a faint warm lift of hope. Very slow tempo around 60 BPM, minor key. Soft felt piano playing a simple low-register melody with long pauses, slow sustained cello and string pads, glassy synth pad underneath, airy and spacious. No drums. Steady even energy with no build, no climax and no ending. Gentle dynamics, no sharp hits, no heavy sub-bass. Instrumental. | 64.0 s (cut from a 96 s take) | true | 720 credits | only take |
| `music/wave_theme_loop.ogg` | Tense, driving cinematic score at a steady 96 BPM in a minor key. Constant low frame drum and muted taiko pulse, repeating low cello and pizzicato string ostinato, dark synth pad and sparse felt piano notes, the same cold palette as a calm ambient piece. Steady even energy with no build, no climax and no ending. Room left in the midrange for gunfire and effects. No cymbal crashes, no sharp hits, no heavy sub-bass. Instrumental. | 65.0 s (cut from a 100 s take) | true | 750 credits | only take |

**Neither take loops as generated.** The wave take is silent for its first 10 s and
the prep take fades in over its first 6 s, both fade out at the end, and neither
repeats itself, so playing a raw take end to start would drop from silence to a
drum hit or a piano note. Each loop was cut from the steady part of its take with
an equal-power dissolve instead. With start S, length N and dissolve length X, the
loop is the take from S for N seconds, except that its first X seconds are the take
at S to S+X fading in (sine curve) while the take at S+N to S+N+X, the music that
followed the cut, fades out (cosine curve). The last sample of the loop is then
followed by the take's own next sample, so the wrap has no waveform step, and the
music dissolves into the opening over X seconds. S, N and X came from a search for
the spot where the two dissolve passages sound most alike (log-mel and chroma
distance and onset pattern), and N was then nudged so the drum hits of the two
passages line up. N is a multiple of 128 samples on purpose: FFmpeg's native Vorbis
encoder pads a stream to a multiple of 128 samples, and the padding would put a
short gap at the wrap (20 to 44 samples when it was tried).

| Asset | S | N | X | Samples |
| --- | --- | --- | --- | --- |
| `music/prep_theme_loop.ogg` | 5.995 s | 64.000 s | 5 s | 3,072,000 |
| `music/wave_theme_loop.ogg` | 16.501 s | 64.997 s | 4 s | 3,119,872 |

The OGGs were encoded from the cut loop (a 32-bit float WAV) without gain or
filters, so the loudness is the take's own: prep -24.9 LUFS (true peak -4.9 dBFS,
0.03% of its energy below 60 Hz), wave -20.5 LUFS (true peak -3.7 dBFS, 0.5% below
60 Hz, 88% below 120 Hz from the low drum).

For HPA-1108 every cue file was measured with
`ffmpeg -nostats -i <file> -af ebur128 -f null -`, and each `volume_db` is its
tier target minus that measured loudness so `file LUFS + volume_db` lands on
the tier. The wave loop reads -20.4 LUFS on the shipped OGG versus the -20.5
above measured before encoding; the wind keeps its existing -25.0 dB setting.

| Cue | File | Tier (target LUFS) | Measured LUFS | `volume_db` |
| --- | --- | --- | ---: | ---: |
| `gun_turret_fire` | `combat/gun_turret_fire.ogg` | Combat (-27) | -19.3 | -7.7 |
| `flame_tower_fire` | `combat/flame_tower_fire.ogg` | Combat (-27) | -22.9 | -4.1 |
| `crystal_lance_fire` | `combat/crystal_lance_fire.ogg` | Combat (-27) | -18.4 | -8.6 |
| `guard_attack` | `combat/guard_attack.ogg` | Combat (-27) | -15.5 | -11.5 |
| `rifleman_shot` | `combat/rifleman_shot.ogg` | Combat (-27) | -18.8 | -8.2 |
| `swarmer_attack` | `combat/swarmer_attack.ogg` | Combat (-27) | -17.9 | -9.1 |
| `spitter_attack` | `combat/spitter_attack.ogg` | Combat (-27) | -18.0 | -9.0 |
| `swarmer_death` | `combat/swarmer_death.ogg` | Combat (-27) | -9.2 | -17.8 |
| `spitter_death` | `combat/spitter_death.ogg` | Combat (-27) | -24.7 | -2.3 |
| `brute_attack` | `combat/brute_attack.ogg` | Heavy combat (-25) | -12.1 | -12.9 |
| `behemoth_attack` | `combat/behemoth_attack.ogg` | Heavy combat (-25) | -11.7 | -13.3 |
| `brute_death` | `combat/brute_death.ogg` | Heavy combat (-25) | -13.3 | -11.7 |
| `behemoth_death` | `combat/behemoth_death.ogg` | Heavy combat (-25) | -12.0 | -13.0 |
| `wave_horn` | `alerts/wave_horn.ogg` | Alert (-20) | -12.2 | -7.8 |
| `freeze_warning` | `alerts/freeze_warning.ogg` | Alert (-20) | -19.2 | -0.8 |
| `victory` | `alerts/victory.ogg` | Alert (-20) | -13.1 | -6.9 |
| `defeat` | `alerts/defeat.ogg` | Alert (-20) | -14.0 | -6.0 |
| `prep_theme` | `music/prep_theme_loop.ogg` | Music bed (-32) | -24.9 | -7.1 |
| `wave_theme` | `music/wave_theme_loop.ogg` | Music bed (-32) | -20.4 | -11.6 |
| `winter_wind` | `ambience/winter_wind_loop.ogg` | Ambience (-45.5) | -20.5 | -25.0 (unchanged) |

```sh
ffmpeg -i LOOP.wav -c:a vorbis -strict experimental -q:a 4 OUTPUT.ogg
```

Both `.import` files set `loop=true` (Godot writes `false`), so the streams repeat
without any code. Measurements of the shipped OGGs, played end to start. The seam
zone runs from 0.5 s before the wrap to 0.5 s after the dissolve; "percentile" says
how rough it is next to every other stretch of the same length in the loop (near 100
would be rougher than anywhere else, 50 is typical):

| Measure | Prep | Wave |
| --- | --- | --- |
| Waveform step at the wrap, as a multiple of the 99th percentile sample step | 1.7 | 0.6 |
| Seam zone, mean spectral step, percentile | 45 | 49 |
| Seam zone, largest spectral step, percentile | 72 | 14 |
| Seam zone, largest level step, percentile | 44 | 17 |
| Dissolve passages, log-mel distance (median over all candidate pairs) | 10.9 dB (11.4) | 4.7 dB (9.5) |
| Dissolve passages, chroma distance (0 = same harmony) | 0.35 | 0.03 |

The wave loop's two dissolve passages are close in harmony and rhythm. The prep take
never repeats, so its dissolve blends two different passages (a dense stretch at
about 70 s of the take into the sparse opening); it is gradual and has no step, but
it is a change of texture, not a repeat. A piano note also lands on the prep wrap, as
it does in the take. The ticket asks for a listening check of each seam; Claude cannot
listen, so these measurements stand in for it until the owner has played each loop end
to start, on speakers and headphones. The measuring and
cutting script (`loopkit.py`) is kept with the project files, not in this repo. The
owner confirmed on 2026-11-28 that their ElevenLabs rights cover shipping these files
in the game and the repository.
