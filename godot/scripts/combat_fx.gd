extends Node3D

## Transient tracer/hit/death flashes and the 20 preloaded OGG sound cues:
## combat one-shots, wave/cold alerts, result stingers, the winter wind and
## the prep/wave music loops.

const CUE_THROTTLE_MS := 150
## Pitch and level spread on each combat one-shot playback.
const RANDOM_PITCH := 1.06
const RANDOM_VOLUME_OFFSET_DB := 1.5
## Positional attenuation: 0 dB inside the listener radius, falling linearly
## to FAR_DB at three radii, then held there so a far fight is never silent.
const FAR_DB := -12.0
## Music hand-off, and the wave horn's temporary music duck.
const MUSIC_FADE_SECONDS := 1.5
const MUSIC_FADE_OUT_DB := -80.0
const MUSIC_DUCK_DB := 10.0
const MUSIC_DUCK_RECOVER_SECONDS := 1.0
const MUSIC_CUES := ["prep_theme", "wave_theme"]
## Best-effort shutdown drain tuning. Two internal mixer blocks (the pinned
## engine mixes in 512-frame blocks) of observed driver-callback time is the
## target, and the deadline bounds a stalled or never-started driver.
const DRAIN_TARGET_FRAMES := 1024
const DRAIN_MIN_CALLBACKS := 2
const DRAIN_TIMEOUT_MS := 500
## Headless Dummy audio: its mixer thread has no observable clock, so after a
## stop it just gets a real-time pause to reclaim the playbacks.
const DUMMY_SETTLE_SECONDS := 0.1
const CUES := {
	"gun_turret_fire": {"stream": preload("res://assets/audio/combat/gun_turret_fire.ogg"), "volume_db": -7.7, "max_polyphony": 2},
	"flame_tower_fire": {"stream": preload("res://assets/audio/combat/flame_tower_fire.ogg"), "volume_db": -4.1, "max_polyphony": 2},
	"crystal_lance_fire": {"stream": preload("res://assets/audio/combat/crystal_lance_fire.ogg"), "volume_db": -8.6, "max_polyphony": 2},
	"guard_attack": {"stream": preload("res://assets/audio/combat/guard_attack.ogg"), "volume_db": -11.5, "max_polyphony": 2},
	"rifleman_shot": {"stream": preload("res://assets/audio/combat/rifleman_shot.ogg"), "volume_db": -8.2, "max_polyphony": 2},
	"swarmer_attack": {"stream": preload("res://assets/audio/combat/swarmer_attack.ogg"), "volume_db": -9.1, "max_polyphony": 2},
	"spitter_attack": {"stream": preload("res://assets/audio/combat/spitter_attack.ogg"), "volume_db": -9.0, "max_polyphony": 2},
	"brute_attack": {"stream": preload("res://assets/audio/combat/brute_attack.ogg"), "volume_db": -12.9, "max_polyphony": 2},
	"behemoth_attack": {"stream": preload("res://assets/audio/combat/behemoth_attack.ogg"), "volume_db": -13.3, "max_polyphony": 2},
	"swarmer_death": {"stream": preload("res://assets/audio/combat/swarmer_death.ogg"), "volume_db": -17.8, "max_polyphony": 2},
	"spitter_death": {"stream": preload("res://assets/audio/combat/spitter_death.ogg"), "volume_db": -2.3, "max_polyphony": 2},
	"brute_death": {"stream": preload("res://assets/audio/combat/brute_death.ogg"), "volume_db": -11.7, "max_polyphony": 2},
	"behemoth_death": {"stream": preload("res://assets/audio/combat/behemoth_death.ogg"), "volume_db": -13.0, "max_polyphony": 2},
	"wave_horn": {"stream": preload("res://assets/audio/alerts/wave_horn.ogg"), "volume_db": -7.8, "max_polyphony": 1, "throttle": false},
	"freeze_warning": {"stream": preload("res://assets/audio/alerts/freeze_warning.ogg"), "volume_db": -0.8, "max_polyphony": 1, "throttle": false},
	"victory": {"stream": preload("res://assets/audio/alerts/victory.ogg"), "volume_db": -6.9, "max_polyphony": 1, "throttle": false},
	"defeat": {"stream": preload("res://assets/audio/alerts/defeat.ogg"), "volume_db": -6.0, "max_polyphony": 1, "throttle": false},
	"winter_wind": {"stream": preload("res://assets/audio/ambience/winter_wind_loop.ogg"), "volume_db": -25.0, "max_polyphony": 1, "loop": true},
	"prep_theme": {"stream": preload("res://assets/audio/music/prep_theme_loop.ogg"), "volume_db": -7.1, "max_polyphony": 1, "loop": true, "throttle": false},
	"wave_theme": {"stream": preload("res://assets/audio/music/wave_theme_loop.ogg"), "volume_db": -11.6, "max_polyphony": 1, "loop": true, "throttle": false},
}

## Attacker kind → attack cue. Kinds without a row (Worker, other
## noncombatants) stay silent; every value must name a CUES entry (asserted
## in _ready).
const ATTACK_CUES := {
	"GunTurret": "gun_turret_fire",
	"FlameTower": "flame_tower_fire",
	"CrystalLance": "crystal_lance_fire",
	"Guard": "guard_attack",
	"Rifleman": "rifleman_shot",
	"Swarmer": "swarmer_attack",
	"Spitter": "spitter_attack",
	"Brute": "brute_attack",
	"Behemoth": "behemoth_attack",
}

## Victim kind → death cue. Friendly kinds have no row and stay silent.
const DEATH_CUES := {
	"Swarmer": "swarmer_death",
	"Spitter": "spitter_death",
	"Brute": "brute_death",
	"Behemoth": "behemoth_death",
}

## Unit corpses: topple over the feet, then fade out.
const CORPSE_TOPPLE_SECONDS := 0.35
const CORPSE_FADE_SECONDS := 0.6
const DEATH_TINT := Color(0.85, 0.7, 0.7, 1.0)
## Freed-unit snapshots older than this many frames never met a kill event.
const FREED_UNIT_FRAMES := 10

var cue_counts: Dictionary = {}
## Unit corpses spawned since the last clear_all (smoke telemetry).
var corpses_spawned := 0
## Positional-listener state written every frame by the controller.
var listener_focus := Vector2.ZERO
var listener_radius := 1.0
var _freed_units: Dictionary = {}
var _live: Array[Node] = []
## cue_id -> Array[AudioStreamPlayer]: one voice per entry in max_polyphony.
var _players: Dictionary = {}
var _last_cue_ms: Dictionary = {}
var _voice_cursors: Dictionary = {}
var _has_played_audio := false
var _music_target := ""
var _music_active := ""
var _music_paused := false
var _music_fade: Tween = null
var _music_fade_cue := ""
var _music_fade_progress := 0.0
var _music_duck: Tween = null
var _music_duck_db := 0.0

func _ready() -> void:
	add_to_group("combat_fx")
	for cue_id in CUES:
		var spec: Dictionary = CUES.get(cue_id, {})
		var stream := spec.get("stream", null) as AudioStream
		# The table owns looping: set it on the inner OGG first so the cast
		# keeps working before a randomizer wraps combat one-shots.
		(stream as AudioStreamOggVorbis).loop = bool(spec.get("loop", false))
		var voice_count := maxi(int(spec.get("max_polyphony", 1)), 1)
		if voice_count > 1:
			# Combat one-shots vary pitch and level per playback; alerts,
			# stingers, loops and music keep their exact stream.
			var randomizer := AudioStreamRandomizer.new()
			randomizer.streams_count = 1
			randomizer.set_stream(0, stream)
			randomizer.random_pitch = RANDOM_PITCH
			randomizer.random_volume_offset_db = RANDOM_VOLUME_OFFSET_DB
			stream = randomizer
		var voices: Array = []
		for _voice in voice_count:
			var player := AudioStreamPlayer.new()
			player.stream = stream
			player.max_polyphony = 1
			player.volume_db = float(spec.get("volume_db", 0.0))
			voices.append(player)
			add_child(player)
		_players[cue_id] = voices
	for cue_id in ATTACK_CUES.values() + DEATH_CUES.values():
		assert(CUES.has(cue_id), "cue map names a missing CUES entry: %s" % str(cue_id))

func _first_voice(cue_id: String) -> AudioStreamPlayer:
	var voices: Array = _players.get(cue_id, [])
	if voices.is_empty():
		return null
	return voices[0] as AudioStreamPlayer

func _table_db(cue_id: String) -> float:
	return float(CUES.get(cue_id, {}).get("volume_db", 0.0))

func _exit_tree() -> void:
	_kill_music_tweens()
	for cue_id in _players:
		for node in _players[cue_id]:
			var player := node as AudioStreamPlayer
			player.stop()
			player.stream = null

## 0 dB inside the listener radius, falling linearly to FAR_DB at three
## radii, then held there. Vector2.INF (no position) stays at 0 dB so alerts,
## stingers and loops are never attenuated.
func distance_db(at: Vector2) -> float:
	if at == Vector2.INF or listener_radius <= 0.0:
		return 0.0
	var radii := listener_focus.distance_to(at) / listener_radius
	if radii <= 1.0:
		return 0.0
	return lerpf(0.0, FAR_DB, minf((radii - 1.0) * 0.5, 1.0))

func play_cue(cue_id: String, at := Vector2.INF) -> void:
	var voices: Array = _players.get(cue_id, [])
	if voices.is_empty():
		return
	var spec: Dictionary = CUES.get(cue_id, {})
	# Combat one-shots share the 150 ms wall-clock throttle; the alert, result
	# and music rows (throttle: false) always fire.
	if bool(spec.get("throttle", true)):
		var now := Time.get_ticks_msec()
		if _last_cue_ms.has(cue_id) and now - int(_last_cue_ms[cue_id]) < CUE_THROTTLE_MS:
			return
		_last_cue_ms[cue_id] = now
	var cursor := int(_voice_cursors.get(cue_id, 0))
	var player := voices[cursor % voices.size()] as AudioStreamPlayer
	_voice_cursors[cue_id] = (cursor + 1) % voices.size()
	player.volume_db = float(spec.get("volume_db", 0.0)) + distance_db(at)
	player.play()
	_has_played_audio = true
	cue_counts[cue_id] = int(cue_counts.get(cue_id, 0)) + 1
	if cue_id == "wave_horn":
		_duck_music()

## Winner-to-cue mapping only; the controller owns the Result edge.
func play_result_cue(winner_team: int) -> void:
	match winner_team:
		1:
			play_cue("victory")
		2:
			play_cue("defeat")

func set_wind_phase(phase: String) -> void:
	var player := _first_voice("winter_wind")
	if player == null:
		return
	match phase:
		"Playing", "Intro":
			player.stream_paused = false
			if not player.playing:
				player.play()
				_has_played_audio = true
				cue_counts["winter_wind"] = int(cue_counts.get("winter_wind", 0)) + 1
		"Paused":
			player.stream_paused = true
		_:
			player.stream_paused = false
			player.stop()

## Explicit music target: Playing picks prep_theme before wave 1 and
## wave_theme after; Paused holds the target; every other phase (Start,
## Intro, Result, pre-refresh) targets none.
func set_music(phase: String, wave: int) -> void:
	if phase == "Paused":
		_set_music_paused(true)
		return
	_set_music_paused(false)
	var target := ""
	if phase == "Playing":
		target = "prep_theme" if wave == 0 else "wave_theme"
	_set_music_target(target)

func _set_music_target(target: String) -> void:
	if target == _music_target:
		return
	_music_target = target
	_kill_music_tweens()
	if target == "":
		_stop_music_tracks()
		return
	var outgoing := _music_active
	if outgoing == target:
		var same := _first_voice(target)
		if same != null:
			same.volume_db = _table_db(target)
			same.stream_paused = _music_paused
		return
	if outgoing != "":
		var old_player := _first_voice(outgoing)
		if old_player != null:
			_music_fade_cue = outgoing
			_music_fade_progress = 0.0
			_apply_music_volumes()
			var tween := create_tween().set_ignore_time_scale(true)
			_music_fade = tween
			tween.tween_method(_set_music_fade_progress, 0.0, 1.0, MUSIC_FADE_SECONDS)
			tween.finished.connect(func() -> void: _finish_music_fade(outgoing, target))
			return
	_start_music_track(target)

func _set_music_fade_progress(progress: float) -> void:
	_music_fade_progress = progress
	_apply_music_volumes()

func _finish_music_fade(outgoing: String, incoming: String) -> void:
	_music_fade = null
	_music_fade_cue = ""
	_music_fade_progress = 0.0
	if _music_target != incoming:
		return
	var old_player := _first_voice(outgoing)
	if old_player != null:
		old_player.stream_paused = false
		old_player.stop()
		old_player.volume_db = _table_db(outgoing)
	_start_music_track(incoming)

func _start_music_track(cue_id: String) -> void:
	var player := _first_voice(cue_id)
	if player == null:
		return
	player.volume_db = _table_db(cue_id) + _music_duck_db
	if not player.playing:
		player.play()
	player.stream_paused = _music_paused
	_music_active = cue_id
	_has_played_audio = true
	cue_counts[cue_id] = int(cue_counts.get(cue_id, 0)) + 1

## One place composes the fade and duck envelopes onto whichever music voice
## is audible: the fading outgoing track (including a duck started mid-fade)
## or the active track once handed over. Stopped tracks are never touched.
func _apply_music_volumes() -> void:
	if _music_fade_cue != "":
		var fading := _first_voice(_music_fade_cue)
		if fading != null:
			var fade_db := lerpf(_table_db(_music_fade_cue), MUSIC_FADE_OUT_DB,
				_music_fade_progress)
			fading.volume_db = fade_db + _music_duck_db
	if _music_active != "" and _music_active != _music_fade_cue:
		var active := _first_voice(_music_active)
		if active != null:
			active.volume_db = _table_db(_music_active) + _music_duck_db

func _stop_music_tracks() -> void:
	for cue_id in MUSIC_CUES:
		for node in _players.get(cue_id, []):
			var player := node as AudioStreamPlayer
			player.stream_paused = false
			player.stop()
			player.volume_db = _table_db(cue_id)
	_music_active = ""
	_music_paused = false

func _set_music_paused(paused: bool) -> void:
	if paused == _music_paused:
		return
	_music_paused = paused
	for cue_id in MUSIC_CUES:
		for node in _players.get(cue_id, []):
			(node as AudioStreamPlayer).stream_paused = paused
	if _music_fade != null and _music_fade.is_valid():
		if paused:
			_music_fade.pause()
		else:
			_music_fade.play()

func _duck_music() -> void:
	_kill_duck_tween()
	if _music_active == "" and _music_fade_cue == "":
		return
	# Duck the audible track now and carry the envelope to the incoming track
	# when a fade hands over, so a horn during a fade stays effective after
	# the old track stops without touching its restored gain.
	_music_duck_db = -MUSIC_DUCK_DB
	_apply_music_volumes()
	var horn_seconds := float((CUES["wave_horn"]["stream"] as AudioStream).get_length())
	var tween := create_tween().set_ignore_time_scale(true)
	_music_duck = tween
	tween.tween_interval(maxf(horn_seconds, 0.0))
	tween.tween_method(_set_music_duck_db, _music_duck_db, 0.0, MUSIC_DUCK_RECOVER_SECONDS)
	tween.finished.connect(func() -> void:
		if _music_duck == tween:
			_music_duck = null
			_music_duck_db = 0.0
			_apply_music_volumes()
	)

func _set_music_duck_db(value: float) -> void:
	_music_duck_db = value
	_apply_music_volumes()

func _kill_music_tweens() -> void:
	if _music_fade != null and _music_fade.is_valid():
		_music_fade.kill()
	_music_fade = null
	_music_fade_cue = ""
	_music_fade_progress = 0.0
	_kill_duck_tween()

func _kill_duck_tween() -> void:
	if _music_duck != null and _music_duck.is_valid():
		_music_duck.kill()
	_music_duck = null
	_music_duck_db = 0.0

func spawn_tracer(from: Vector3, to: Vector3) -> void:
	var span := to - from
	if span.length() < 0.5:
		return
	var mesh := BoxMesh.new()
	mesh.size = Vector3(0.08, 0.08, span.length())
	var view := _spawn_transient(mesh, Color(1.0, 0.9, 0.4), 0.1)
	view.look_at_from_position((from + to) * 0.5, to, Vector3.UP)

func spawn_hit(position: Vector3) -> void:
	_flash(position, Color(1.0, 0.8, 0.2), 0.25, 0.12)

## A kill despawns the unit in the fixed tick, and Godot frees its view at
## the end of that physics step — before the frame's event drain. Each
## visible painted unit view therefore hands its last presentation here as it
## is freed (unit_view.gd), keyed by unit id, and the kill event's death
## effect topples it. Views freed without a kill (restart, fog) just expire.
func remember_freed_unit(unit_id: int, sprite: Sprite3D, base: Texture2D, view_axis: Vector3) -> void:
	_freed_units[unit_id] = {
		"view_axis": view_axis,
		"texture": base,
		"pixel_size": sprite.pixel_size,
		"offset": sprite.offset,
		"flip_h": sprite.flip_h,
		"transform": sprite.global_transform,
		"frame": Engine.get_process_frames(),
	}

## The death burst, plus — when `unit_id` names a painted unit view freed
## this frame — its corpse: the base pose toppling over its feet, then fading.
func spawn_death(position: Vector3, unit_id := -1) -> void:
	_flash(position, Color(0.9, 0.2, 0.15), 0.9, 0.3)
	if _freed_units.has(unit_id):
		_spawn_corpse(_freed_units[unit_id])
		_freed_units.erase(unit_id)

func _process(_delta: float) -> void:
	if _freed_units.is_empty():
		return
	var now := Engine.get_process_frames()
	for unit_id in _freed_units.keys():
		if now - int(_freed_units[unit_id]["frame"]) > FREED_UNIT_FRAMES:
			_freed_units.erase(unit_id)

func _spawn_corpse(snapshot: Dictionary) -> void:
	var corpse := Sprite3D.new()
	corpse.texture = snapshot["texture"]
	corpse.pixel_size = snapshot["pixel_size"]
	corpse.centered = false
	corpse.offset = snapshot["offset"]
	corpse.flip_h = snapshot["flip_h"]
	corpse.billboard = BaseMaterial3D.BILLBOARD_DISABLED
	corpse.shaded = false
	corpse.alpha_cut = SpriteBase3D.ALPHA_CUT_DISABLED
	corpse.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	corpse.modulate = DEATH_TINT
	add_child(corpse)
	corpse.global_transform = snapshot["transform"]
	_live.append(corpse)
	corpses_spawned += 1
	# Topple away from the facing direction, then fade. Real time like the
	# other transients, so 20x smoke runs still free it promptly.
	var fall := deg_to_rad(80.0) * (-1.0 if corpse.flip_h else 1.0)
	var tween := corpse.create_tween().set_ignore_time_scale(true)
	# Roll about the camera view axis through the feet: the upright sprite
	# then turns rigidly on screen instead of stretching as it falls.
	var standing: Transform3D = snapshot["transform"]
	var axis: Vector3 = snapshot["view_axis"]
	var roll := func(angle: float) -> void:
		corpse.global_transform = Transform3D(Basis(axis, angle) * standing.basis, standing.origin)
	tween.tween_method(roll, 0.0, fall, CORPSE_TOPPLE_SECONDS) \
			.set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_IN)
	tween.tween_property(corpse, "modulate:a", 0.0, CORPSE_FADE_SECONDS)
	var ref: WeakRef = weakref(corpse)
	tween.finished.connect(func() -> void:
		var node: Variant = ref.get_ref()
		if node != null:
			_live.erase(node)
			node.queue_free()
	)

func effect_count() -> int:
	return _live.size()

## Frees every live transient (restart hygiene); the sound player stays.
func clear_all() -> void:
	for node in _live:
		node.queue_free()
	_live.clear()
	_kill_music_tweens()
	for cue_id in _players:
		for node in _players[cue_id]:
			var player := node as AudioStreamPlayer
			# Normalize the wind's pause so the next session starts unpaused.
			player.stream_paused = false
			player.stop()
			player.volume_db = _table_db(cue_id)
	_music_target = ""
	_music_active = ""
	_music_paused = false
	cue_counts.clear()
	_last_cue_ms.clear()
	_voice_cursors.clear()
	corpses_spawned = 0
	_freed_units.clear()

## Best-effort audio quiesce before quitting. Godot exposes no acknowledgement
## that a stopped playback was reclaimed: the mixer thread only queues it for
## deletion on a mixer-block boundary, and the only observable signal is the
## audio driver's per-callback clock. Each observed clock reset is one driver
## callback; the audio time sampled between callbacks is credited until two
## 512-frame mixer blocks have passed. This is a bounded mitigation, not proof:
## callbacks can be missed, a stalled driver cannot be drained, and devices
## whose callbacks are far smaller than a mixer block can still hit the
## deadline. The caller quits either way and reports the fallback.
## `clock`/`timeout_ms`/`mix_rate` are injectable for the focused shutdown
## test. The deadline is frame-polled (not a hard upper bound: a stalled frame
## or the driver-locked clock read can overrun it) and is rechecked after the
## await and clock read, so a resumed iteration past it returns the fallback
## instead of reporting success.
func stop_and_drain(clock: Callable = Callable(), timeout_ms := DRAIN_TIMEOUT_MS, mix_rate := 0.0) -> bool:
	_kill_music_tweens()
	var any_playing := false
	for cue_id in _players:
		for node in _players[cue_id]:
			var player := node as AudioStreamPlayer
			if player.playing or player.has_stream_playback():
				any_playing = true
			player.stream_paused = false
			player.stop()
			player.volume_db = _table_db(cue_id)
	_music_target = ""
	_music_active = ""
	_music_paused = false
	# Dummy/headless drivers have no mixer thread resetting get_time_since_last_mix(),
	# so they get a short fixed pause instead (a single frame can end before the
	# Dummy mixer thread reclaims the stopped playbacks, which then show up as
	# leaks at exit); an untouched audio setup has no stopped playback to
	# reclaim. Injected-clock tests bypass this shortcut so all drain branches
	# remain testable.
	if not clock.is_valid() and (AudioServer.get_driver_name() == "Dummy" \
			or (not any_playing and not _has_played_audio)):
		var settle := any_playing or _has_played_audio
		_has_played_audio = false
		var tree := get_tree()
		if tree != null:
			await tree.process_frame
			if settle:
				await tree.create_timer(DUMMY_SETTLE_SECONDS, true, false, true).timeout
		return true
	var read_clock: Callable = clock if clock.is_valid() else AudioServer.get_time_since_last_mix
	var rate := mix_rate if mix_rate > 0.0 else float(AudioServer.get_mix_rate())
	var last: float = read_clock.call()
	var callbacks := 0
	var credited := 0
	var deadline := Time.get_ticks_msec() + timeout_ms
	while true:
		await get_tree().process_frame
		var mix: float = read_clock.call()
		if Time.get_ticks_msec() >= deadline:
			return false
		if mix < last:
			callbacks += 1
			# The first reset only syncs the window: its interval may start
			# before the stop, so it is never credited.
			if callbacks >= DRAIN_MIN_CALLBACKS:
				credited += int(last * rate)
				if credited >= DRAIN_TARGET_FRAMES:
					return true
		last = mix
	return false

func _flash(position: Vector3, color: Color, size: float, lifetime: float) -> void:
	var mesh := SphereMesh.new()
	mesh.radius = size
	mesh.height = size * 2.0
	var view := _spawn_transient(mesh, color, lifetime)
	view.position = position

func _spawn_transient(mesh: Mesh, color: Color, lifetime: float) -> MeshInstance3D:
	var view := MeshInstance3D.new()
	view.mesh = mesh
	var material := StandardMaterial3D.new()
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.albedo_color = color
	view.material_override = material
	add_child(view)
	_live.append(view)
	# Real-time lifetime: SceneTreeTimer otherwise scales with the sim-speed
	# multiplier, which would make 20x runs flash for a few milliseconds.
	# Weakref capture: clear_all() on restart may free the view first, and a
	# strong freed capture makes Godot log a capture error on every expiry.
	var ref: WeakRef = weakref(view)
	get_tree().create_timer(lifetime, true, false, true).timeout.connect(func() -> void:
		var node: Variant = ref.get_ref()
		if node != null:
			_live.erase(node)
			node.queue_free()
	)
	return view
