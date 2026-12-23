extends Panel

## Underground drawer view attached directly to the existing UndergroundPanel.
## It is the single owner of the panel's visual arming state and of the
## runtime-created room/slot Buttons. The battlefield controller keeps Tab/Esc
## input, the Playing gate, bridge dispatch and command feedback; it also wires
## the static Excavate button directly. This script resolves the armed room
## kind and emits `room_requested` for slot builds.

const HudHelpers := preload("res://scripts/hud_helpers.gd")
const I18n := preload("res://scripts/i18n.gd")

signal room_requested(level: int, slot: int, kind: String)

## Text painted over the Frostline frames gets a dark outline and, for the
## kind tiles, a translucent strip: the existing art stays, but names, prices
## and construction readouts no longer compete with the frame detail.
const TEXT_OUTLINE := Color(0.02, 0.03, 0.05, 0.95)
const TEXT_OUTLINE_SIZE := 2

@onready var _header: Label = $HeaderLabel
@onready var _excavate: Button = $ExcavateButton
@onready var _kinds: Container = $KindsBox
@onready var _armed_detail: RichTextLabel = $ArmedDetail
@onready var _levels: Container = $ScrollContainer/LevelsBox
## Themed dig bar and snapshot-derived remaining-time readout, below the
## Excavate control and outside the clipped 152 px level viewport.
@onready var _dig_progress: ProgressBar = $DigProgress
@onready var _dig_time: Label = $DigTime
## Static underground catalogue rows (name/min_level/cost/seconds), cached
## once from the catalogue's "underground" block. Every dynamic value (depth,
## dig, slots) arrives through the controller's per-tick refresh.
var _rooms: Array[Dictionary] = []
var _slots_per_level := 4
## Index into `_rooms` of the armed room kind (-1 = none armed); the panel's
## only selection state — slots derive eligibility from it every refresh.
var _armed_index := -1
var _kind_buttons: Array[Button] = []
## The controller-provided read-only snapshot of the last refresh, reused only
## to re-render slot eligibility immediately after an arm click; never a
## second bridge read or a gameplay copy.
var _snapshot: Dictionary = {}
var _phase := ""
## Kind buttons paint the active theme's Tile styles. Slot rows stay quiet:
## only an occupied room keeps the painted steel frame, while locked and
## actionable empties are flat plates with their own border weight and their
## state text (`L3` + lock glyph / `Empty`). `_recessed` remains the unarmed
## empty recess, matching the production queue's empties.
var _tile_normal: StyleBox
var _locked_plate := StyleBoxFlat.new()
var _actionable_plate := StyleBoxFlat.new()
var _recessed := StyleBoxFlat.new()

func _ready() -> void:
	var catalogue: Dictionary = GrusBridge.catalogue_snapshot()
	var underground_catalogue: Dictionary = catalogue.get("underground", {})
	var ug_rooms: Dictionary = underground_catalogue.get("rooms", {})
	_tile_normal = _slot_plate(get_theme_stylebox("normal", "Tile"), Color(0.62, 0.67, 0.72))
	_locked_plate.bg_color = Color(0.04, 0.05, 0.06, 0.94)
	_locked_plate.border_color = Color(0.3, 0.32, 0.34, 0.85)
	_locked_plate.set_border_width_all(1)
	_locked_plate.set_corner_radius_all(5)
	_actionable_plate.bg_color = Color(0.05, 0.12, 0.14, 0.92)
	_actionable_plate.border_color = Color(0.35, 0.86, 0.94, 0.95)
	_actionable_plate.set_border_width_all(2)
	_actionable_plate.set_corner_radius_all(5)
	_recessed.bg_color = Color(0.05, 0.07, 0.09, 0.92)
	_recessed.border_color = Color(0.24, 0.3, 0.35, 0.8)
	_recessed.set_border_width_all(1)
	_recessed.set_corner_radius_all(5)
	for kind in underground_catalogue.get("room_kinds", []):
		var ug_entry: Dictionary = ug_rooms.get(str(kind), {})
		if ug_entry.is_empty():
			continue
		ug_entry["name"] = str(kind)
		_rooms.append(ug_entry)
	_slots_per_level = maxi(int(underground_catalogue.get("slots", 4)), 1)
	# One ordinary toggle Button per room kind, built from the catalogue in
	# wire-name order: clicking arms the kind (the only selection state);
	# tooltips carry the full catalogue cost/time/effect.
	for index in _rooms.size():
		var ug_entry: Dictionary = _rooms[index]
		var kind_button := Button.new()
		kind_button.toggle_mode = true
		kind_button.add_theme_font_size_override("font_size", 14)
		kind_button.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
		# HPA-698 visual follow-up: the icon is the tile's dominant read. The
		# 72 px tile keeps a 34 px icon on top and the unchanged 32 px clear
		# name/price band at the bottom, so the icon no longer competes with
		# the labels for the same pixels.
		kind_button.custom_minimum_size = Vector2(52, 72)
		kind_button.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		var kind := str(ug_entry.get("name", ""))
		kind_button.set_meta("kind", kind)
		# Available kinds paint the normal steel Tile, armed the cyan pressed
		# Tile and not-yet-unlocked kinds the locked Tile (mockup-4 states).
		kind_button.theme_type_variation = &"Tile"
		var room_icon := HudHelpers.icon_for_kind("underground", kind)
		if room_icon != null:
			kind_button.icon = room_icon
			kind_button.add_theme_constant_override("icon_max_width", 34)
			kind_button.icon_alignment = HORIZONTAL_ALIGNMENT_CENTER
			kind_button.vertical_icon_alignment = VERTICAL_ALIGNMENT_TOP
			kind_button.add_theme_color_override("icon_disabled_color", Color(1, 1, 1, 0.85))
			# Clear label area over the painted bottom bevel; the icon above it
			# stays on the untouched tile art.
			var label_backing := ColorRect.new()
			label_backing.name = "KindLabelBacking"
			label_backing.color = Color(0.03, 0.05, 0.07, 0.82)
			label_backing.mouse_filter = Control.MOUSE_FILTER_IGNORE
			label_backing.set_anchors_and_offsets_preset(Control.PRESET_BOTTOM_WIDE)
			label_backing.offset_top = -32.0
			label_backing.offset_bottom = 0.0
			kind_button.add_child(label_backing)
			var name_label := Label.new()
			name_label.name = "KindLabel"
			name_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
			name_label.add_theme_font_size_override("font_size", 13)
			name_label.add_theme_color_override("font_outline_color", TEXT_OUTLINE)
			name_label.add_theme_constant_override("outline_size", TEXT_OUTLINE_SIZE)
			name_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
			name_label.set_anchors_and_offsets_preset(Control.PRESET_BOTTOM_WIDE)
			name_label.offset_top = -32.0
			name_label.offset_bottom = -16.0
			kind_button.add_child(name_label)
		# Catalogue price and min-level badge: the mockup's readable kind
		# tiles without a second price table.
		var cost_label := RichTextLabel.new()
		cost_label.name = "KindCostLabel"
		cost_label.bbcode_enabled = true
		cost_label.scroll_active = false
		cost_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
		cost_label.add_theme_font_size_override("normal_font_size", 13)
		cost_label.add_theme_color_override("font_outline_color", TEXT_OUTLINE)
		cost_label.add_theme_constant_override("outline_size", TEXT_OUTLINE_SIZE)
		cost_label.set_anchors_and_offsets_preset(Control.PRESET_BOTTOM_WIDE)
		cost_label.offset_top = -16.0
		cost_label.offset_bottom = 0.0
		kind_button.add_child(cost_label)
		var level_label := Label.new()
		level_label.name = "KindLevelLabel"
		level_label.text = "L%d" % int(ug_entry.get("min_level", 1))
		level_label.add_theme_font_size_override("font_size", 12)
		level_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		level_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
		level_label.add_theme_color_override("font_color", Color(0.98, 0.78, 0.45))
		level_label.add_theme_color_override("font_outline_color", TEXT_OUTLINE)
		level_label.add_theme_constant_override("outline_size", TEXT_OUTLINE_SIZE)
		level_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
		# The badge sits over the larger room icon, so it carries its own small
		# dark plate: the required level stays readable without relying on the
		# icon's colours underneath it.
		var level_chip := StyleBoxFlat.new()
		level_chip.bg_color = Color(0.03, 0.05, 0.07, 0.82)
		level_chip.border_color = Color(0.98, 0.78, 0.45, 0.55)
		level_chip.set_border_width_all(1)
		level_chip.set_corner_radius_all(3)
		level_chip.content_margin_left = 2.0
		level_chip.content_margin_right = 3.0
		level_chip.content_margin_top = 0.0
		level_chip.content_margin_bottom = 0.0
		level_label.add_theme_stylebox_override("normal", level_chip)
		level_label.set_anchors_and_offsets_preset(Control.PRESET_TOP_RIGHT)
		level_label.offset_left = -28.0
		level_label.offset_right = -3.0
		level_label.offset_top = 2.0
		level_label.offset_bottom = 19.0
		kind_button.add_child(level_label)
		kind_button.toggled.connect(_on_kind_toggled.bind(index))
		_kinds.add_child(kind_button)
		_kind_buttons.append(kind_button)
	var excavate_icon := HudHelpers.icon_for_kind("underground", "Excavate")
	if excavate_icon != null:
		_excavate.icon = excavate_icon
		_excavate.add_theme_constant_override("icon_max_width", 20)
	_render_kind_texts()

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and is_node_ready():
		_render_kind_texts()
		if not _snapshot.is_empty():
			refresh(_snapshot, _phase)

## Names, prices and tooltips of the room-kind tiles. The price is here because
## its icons carry translated alt text.
func _render_kind_texts() -> void:
	for index in _kind_buttons.size():
		var button := _kind_buttons[index]
		var short_name := display_name(str(_rooms[index].get("name", "")))
		var name_label := button.get_node_or_null("KindLabel") as Label
		# A tile without art falls back to its own text.
		if name_label == null:
			button.text = short_name
		else:
			button.accessibility_name = short_name
			name_label.text = short_name
		var cost_label := button.get_node("KindCostLabel") as RichTextLabel
		cost_label.text = "[center]%s[/center]" % HudHelpers.cost_markup(_rooms[index], 12)
		button.tooltip_text = _kind_tooltip(_rooms[index])

## Wide-slot copy of the active theme's steel Tile plate for occupied rooms:
## same texture path and 9-slice frame, slimmer edge and dimmed modulation so
## the square artwork stretched across an 84 × 48 slot no longer competes
## with the room name and benefit. Kind tiles keep untouched theme plates.
func _slot_plate(source: StyleBox, tint := Color.WHITE) -> StyleBox:
	var plate := source.duplicate() as StyleBoxTexture
	if plate == null:
		return source
	plate.modulate_color = tint
	plate.texture_margin_left = 10.0
	plate.texture_margin_right = 10.0
	return plate

## Dynamic refresh driven by the controller's existing visibility/tick gate.
## Level rows mirror the snapshot's level count — appended when a dig
## completes, rebuilt only on the depth-shrinking reseed — so a live press is
## never freed out from under a click. Live text (dig countdown, build
## progress, benefit lines, eligibility) refreshes per refresh from the
## read-only snapshot plus the static catalogue. No dig-price or
## room-effects math lives here — the snapshot carries the Rust numbers.
func refresh(snap: Dictionary, phase: String) -> void:
	_snapshot = snap
	_phase = phase
	_sync_rows(snap)
	_refresh_header(snap, phase)
	_refresh_kinds(snap)
	_refresh_armed_detail()
	_refresh_slots(snap, phase)

## Restart clears the transient armed room kind; the controller's open-panel
## refresh already clears the rows from the reseeded empty snapshot.
func reset() -> void:
	_armed_index = -1
	for kind_button in _kind_buttons:
		kind_button.set_pressed_no_signal(false)

## The short painted name; command status lines use it too.
func display_name(kind: String) -> String:
	match kind:
		"Shelter":
			return tr("Shelter")
		"Greenhouse":
			return tr("Green")
		"CoalVein":
			return tr("Coal", "room")
		"GeothermalTap":
			return tr("Tap")
		"Lab":
			return tr("Lab")
		"DeepMine":
			return tr("Mine")
	return kind

## Keep one row per snapshot level. Growth only ever appends (a level row
## appears exactly when a dig completes), so existing slot buttons — and
## any press in flight on them — are never freed mid-click. Depth shrinks
## only through a match reseed, the one case that still rebuilds.
func _sync_rows(snap: Dictionary) -> void:
	var levels: Array = snap.get("levels", [])
	var rows := _levels.get_child_count()
	if levels.size() < rows:
		for child in _levels.get_children():
			_levels.remove_child(child)
			child.queue_free()
		rows = 0
	for index in range(rows, levels.size()):
		_add_row(int(levels[index].get("level", index + 1)))

func _add_row(level_number: int) -> void:
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 2)
	var level_label := Label.new()
	level_label.text = "L%d" % level_number
	level_label.custom_minimum_size = Vector2(24, 48)
	level_label.add_theme_font_size_override("font_size", 14)
	row.add_child(level_label)
	for slot_index in _slots_per_level:
		var button := Button.new()
		button.add_theme_font_size_override("font_size", 13)
		# Button draws `outline_size` and `font_outline_color` (no shadow
		# theme item exists for it): the name uses a 3 px dark edge over the
		# painted frame instead of the previous 2 px override.
		button.add_theme_constant_override("outline_size", 3)
		# The smoke's actual-text guard measures exactly this layout: a left
		# icon and centred, unwrapped LTR text. Keep it explicit so a later
		# change cannot silently move the glyphs outside the measured rect.
		button.alignment = HORIZONTAL_ALIGNMENT_CENTER
		button.icon_alignment = HORIZONTAL_ALIGNMENT_LEFT
		button.vertical_icon_alignment = VERTICAL_ALIGNMENT_CENTER
		button.expand_icon = false
		button.add_theme_color_override("font_disabled_color", Color(0.92, 0.94, 0.96))
		button.add_theme_color_override("font_outline_color", TEXT_OUTLINE)
		button.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
		button.custom_minimum_size = Vector2(84, 48)
		button.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		button.pressed.connect(_on_slot_pressed.bind(level_number, slot_index))
		# Construction percent sits in the tile's top-right corner like the
		# mockup's timer, so the room name keeps the centre and never shares a
		# line with a percentage that could ellipsize.
		var percent := Label.new()
		percent.name = "SlotPercent"
		percent.visible = false
		percent.mouse_filter = Control.MOUSE_FILTER_IGNORE
		percent.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
		percent.vertical_alignment = VERTICAL_ALIGNMENT_TOP
		percent.add_theme_font_size_override("font_size", 11)
		percent.add_theme_color_override("font_color", Color(0.98, 0.86, 0.62))
		percent.add_theme_color_override("font_outline_color", TEXT_OUTLINE)
		percent.add_theme_constant_override("outline_size", TEXT_OUTLINE_SIZE)
		percent.set_anchors_and_offsets_preset(Control.PRESET_TOP_RIGHT)
		percent.offset_left = -40.0
		percent.offset_top = 1.0
		percent.offset_right = -3.0
		percent.offset_bottom = 15.0
		button.add_child(percent)
		# Completed rooms keep their snapshot benefit always visible at the
		# bottom of the plate; it is the same Rust-computed effect string the
		# tooltip carries, never copied here. A compact dark band right of the
		# room icon keeps it clear of the painted bottom bevel.
		var benefit_backing := ColorRect.new()
		benefit_backing.name = "SlotBenefitBacking"
		benefit_backing.visible = false
		benefit_backing.mouse_filter = Control.MOUSE_FILTER_IGNORE
		benefit_backing.color = Color(0.03, 0.05, 0.07, 0.88)
		benefit_backing.set_anchors_and_offsets_preset(Control.PRESET_BOTTOM_WIDE)
		benefit_backing.offset_left = 26.0
		benefit_backing.offset_top = -17.0
		benefit_backing.offset_right = -2.0
		benefit_backing.offset_bottom = -1.0
		button.add_child(benefit_backing)
		var benefit := Label.new()
		benefit.name = "SlotBenefit"
		benefit.visible = false
		benefit.mouse_filter = Control.MOUSE_FILTER_IGNORE
		benefit.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		benefit.vertical_alignment = VERTICAL_ALIGNMENT_BOTTOM
		# The compact bold face is the same one the HUD uses for live numeric
		# callouts; at 12 px it reads above the frame and still fits the band.
		benefit.add_theme_font_override("font", _levels.get_theme_font("font", "Header"))
		benefit.add_theme_font_size_override("font_size", 12)
		benefit.add_theme_color_override("font_color", Color(0.78, 0.96, 0.8))
		benefit.add_theme_color_override("font_outline_color", TEXT_OUTLINE)
		benefit.add_theme_constant_override("outline_size", TEXT_OUTLINE_SIZE)
		benefit.set_anchors_and_offsets_preset(Control.PRESET_BOTTOM_WIDE)
		benefit.offset_left = 26.0
		benefit.offset_top = -16.0
		benefit.offset_right = -2.0
		benefit.offset_bottom = -2.0
		button.add_child(benefit)
		row.add_child(button)
	_levels.add_child(row)

func _refresh_header(snap: Dictionary, phase: String) -> void:
	var playing := phase == "Playing"
	var depth := int(snap.get("depth", 0))
	var target := int(snap.get("target", 1))
	var cost_text := HudHelpers.cost_text(snap.get("next_cost", {}))
	var excavating := bool(snap.get("excavating", false))
	var remaining_seconds := maxi(ceili(float(snap.get("remaining", 0.0))), 0)
	var dig_line := ""
	if excavating:
		dig_line = tr("L%d dig · %d%% · %ds left") % [
			target, roundi(float(snap.get("progress", 0.0)) * 100.0), remaining_seconds]
	else:
		dig_line = tr("L%d dig · %s · %ds") % [target, cost_text, int(snap.get("next_seconds", 0))]
	# Two bounded lines keep the room-kind row's icon room while giving the
	# snapshot's full price/time its own line: the fixed 404 px header holds
	# every u32 depth, price and duration this snapshot can project. While
	# playing the header names Esc; a non-playing drawer says it is
	# inspection-only instead (the Pause/Result overlay names the phase).
	_header.text = tr("UNDERGROUND · depth %d · %s\n%s") % [
		depth, tr("Esc closes") if playing else tr("inspection only"), dig_line]
	# The themed bar mirrors the snapshot's single active dig, never a timer
	# of its own; it sits outside the clipped level rows and hides when idle.
	_dig_progress.visible = excavating
	_dig_time.visible = excavating
	if excavating:
		_dig_progress.value = float(snap.get("progress", 0.0))
		_dig_time.text = tr("%ds left") % remaining_seconds
		_excavate.disabled = true
		_excavate.text = tr("Digging L%d · %d%%") % [
			target, roundi(float(snap.get("progress", 0.0)) * 100.0)]
	else:
		_excavate.disabled = not playing
		# The header line always carries the full price/time; the button keeps
		# the terse form so deeper (longer) prices can never clip.
		_excavate.text = tr("Excavate L%d") % target

## A kind Button becomes selectable once the completed depth reaches its
## catalogue min_level; the pressed look marks the armed kind.
func _refresh_kinds(snap: Dictionary) -> void:
	var depth := int(snap.get("depth", 0))
	for index in _kind_buttons.size():
		var button := _kind_buttons[index]
		var min_level := int(_rooms[index].get("min_level", 1))
		button.disabled = depth < min_level
		var name_label := button.get_node_or_null("KindLabel") as Label
		if name_label != null:
			var color_name := "font_disabled_color" if button.disabled else "font_color"
			name_label.add_theme_color_override("font_color", button.get_theme_color(color_name))

## Per-refresh slot update against the live snapshot and the armed kind:
## empty slots act only with a kind armed, only on rows at or above its
## min_level, and only while Playing; shallower rows stay disabled and say
## why. Occupied/constructing slots are never actionable. Every branch sets
## its own Tile plate so a disabled completed room never inherits the theme's
## locked disabled tile.
func _refresh_slots(snap: Dictionary, phase: String) -> void:
	var playing := phase == "Playing"
	var levels: Array = snap.get("levels", [])
	var armed := _armed_index >= 0 and _armed_index < _rooms.size()
	var armed_entry: Dictionary = _rooms[_armed_index] if armed else {}
	var armed_min := int(armed_entry.get("min_level", 1)) if armed else 0
	for row_index in mini(_levels.get_child_count(), levels.size()):
		var row: Node = _levels.get_child(row_index)
		var level_number := int(levels[row_index].get("level", 0))
		var slots: Array = levels[row_index].get("slots", [])
		for slot_index in mini(_slots_per_level, slots.size()):
			var button := row.get_child(slot_index + 1) as Button
			var slot: Dictionary = slots[slot_index]
			var kind := str(slot.get("kind", ""))
			var percent := button.get_node("SlotPercent") as Label
			var benefit := button.get_node("SlotBenefit") as Label
			var benefit_backing := button.get_node("SlotBenefitBacking") as ColorRect
			if kind == "":
				button.icon = null
				percent.visible = false
				benefit.visible = false
				benefit_backing.visible = false
				if armed and level_number < armed_min:
					button.text = "L%d" % armed_min
					button.tooltip_text = tr("%s requires L%d") % [
						HudHelpers.local_name(str(armed_entry.get("name", ""))), armed_min]
					button.accessibility_name = tr("%s requires L%d") % [
						display_name(str(armed_entry.get("name", ""))), armed_min]
					button.disabled = true
					button.icon = HudHelpers.icon_for_kind("status", "Locked")
					if button.icon != null:
						button.add_theme_constant_override("icon_max_width", 22)
						button.add_theme_color_override("icon_disabled_color", Color(1, 1, 1, 0.95))
					_set_slot_plate(button, _locked_plate, "locked")
				elif armed:
					button.text = "Empty"
					button.tooltip_text = _kind_tooltip(armed_entry)
					button.accessibility_name = "Empty slot"
					button.disabled = not playing
					_set_slot_plate(button, _actionable_plate, "armed")
				else:
					button.text = "Empty"
					button.tooltip_text = "Arm a room kind above"
					button.accessibility_name = "Empty slot"
					button.disabled = true
					_set_slot_plate(button, _recessed, "recessed")
				continue
			var display := display_name(kind)
			button.accessibility_name = display
			button.icon = HudHelpers.icon_for_kind("underground", kind)
			if button.icon != null:
				button.add_theme_constant_override("icon_max_width", 20)
				button.add_theme_color_override("icon_disabled_color", Color(1, 1, 1, 0.85))
			if bool(slot.get("complete", false)):
				button.text = display
				var shown_benefit := _benefit_text(slot)
				benefit.text = shown_benefit
				benefit.visible = not benefit.text.is_empty()
				benefit_backing.visible = benefit.visible
				percent.visible = false
				button.tooltip_text = tr("%s — complete: %s") % [
					HudHelpers.local_name(kind), _tooltip_benefit(slot)]
			else:
				button.text = display
				percent.text = "%d%%" % roundi(float(slot.get("progress", 0.0)) * 100.0)
				percent.visible = true
				benefit.visible = false
				benefit_backing.visible = false
				button.tooltip_text = tr("%s — building, %ds left") % [
					HudHelpers.local_name(kind), maxi(ceili(float(slot.get("remaining", 0.0))), 0)]
			button.disabled = true
			_set_slot_plate(button, _tile_normal, "occupied")

## Explicit per-branch plate. A disabled Button paints its `disabled` style,
## so all four states are set: an occupied room keeps the normal steel tile
## instead of the theme's locked disabled tile. The meta cache avoids
## re-notifying every slot's theme on each 20 Hz refresh.
func _set_slot_plate(button: Button, plate: StyleBox, plate_name: String) -> void:
	if str(button.get_meta("plate", "")) == plate_name:
		return
	button.set_meta("plate", plate_name)
	for state in ["normal", "hover", "pressed", "disabled"]:
		button.add_theme_stylebox_override(state, plate)

## Arming is the panel's only selection state: pressing a kind button arms
## it (exclusively), pressing the armed one again disarms; slot eligibility
## recomputes from the catalogue + last snapshot immediately.
func _on_kind_toggled(pressed: bool, index: int) -> void:
	if pressed:
		_armed_index = index
		for other in _kind_buttons.size():
			_kind_buttons[other].set_pressed_no_signal(other == index)
	else:
		_armed_index = -1
	refresh(_snapshot, _phase)

## An eligible empty-slot click resolves the armed kind and emits the intent
## with this 1-based level and 0-based slot; disabled Buttons never fire, and
## Rust revalidates everything authoritatively.
func _on_slot_pressed(level: int, slot: int) -> void:
	if _armed_index < 0 or _armed_index >= _rooms.size():
		return
	room_requested.emit(level, slot, str(_rooms[_armed_index].get("name", "")))

## Armed kind effect line: the same Rust-computed effect/tooltip text as the
## tile, rendered in the drawer's one static status row. Restart/reset leaves
## only the "arm a kind" hint.
func _refresh_armed_detail() -> void:
	var armed := _armed_index >= 0 and _armed_index < _rooms.size()
	if not armed:
		_armed_detail.text = "Arm a room kind — hover a tile for cost and effect"
		return
	var entry: Dictionary = _rooms[_armed_index]
	_armed_detail.text = tr("[color=#8fd18f]%s[/color] · %s · %ds") % [
		display_name(str(entry.get("name", ""))), _effect_text(entry),
		int(entry.get("seconds", 0))]

## The Rust-computed effect and benefit lines, in the chosen language.
func _effect_text(entry: Dictionary) -> String:
	return I18n.render(entry.get("effect_message", []))

func _benefit_text(slot: Dictionary) -> String:
	return I18n.render(slot.get("benefit_message", []))

## The slot's short line may drop the resource beside its icon ("slot"
## context); the tooltip has room to name it.
func _tooltip_benefit(slot: Dictionary) -> String:
	var message: Array = slot.get("benefit_message", []).duplicate(true)
	for phrase in message:
		phrase.erase("context")
	return I18n.render(message)

## The full kind tooltip: catalogue name, cost, build time and the
## Rust-computed effect line — straight off the static catalogue row,
## never retyped here.
func _kind_tooltip(entry: Dictionary) -> String:
	return tr("%s — Requires L%d\nCost: %s · Build: %ds\n%s") % [
		HudHelpers.local_name(str(entry.get("name", ""))), int(entry.get("min_level", 1)),
		HudHelpers.cost_text(entry), int(entry.get("seconds", 0)), _effect_text(entry)]
