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
