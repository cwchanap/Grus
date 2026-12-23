extends RefCounted

## What the underground's views share: the output pictures and number formats.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const I18n := preload("res://scripts/i18n.gd")

## Output kind -> icon folder.
const OUTPUT_ICONS := {
	"Population": "status", "Food": "resources", "Scrap": "resources", "Coal": "resources",
	"Heat": "resources", "Research": "status",
}
const PER_SECOND := ["Food", "Scrap", "Coal", "Research"]

static func output_icon(kind: String) -> Texture2D:
	var file := "research_progress" if kind == "Research" else kind
	return HudStyle.icon(str(OUTPUT_ICONS.get(kind, "resources")), file)

## "+10", "+0.5": no trailing ".0".
static func amount_text(output: Dictionary) -> String:
	return "+" + str(snappedf(float(output.get("amount", 0.0)), 0.001)).trim_suffix(".0")

## The same, marked as per second where the output is a rate.
static func rate_text(output: Dictionary) -> String:
	var amount := amount_text(output)
	if not PER_SECOND.has(str(output.get("kind", ""))):
		return amount
	return I18n.t("+%s/s") % amount.trim_prefix("+")

static func clock(seconds: float) -> String:
	var whole := maxi(ceili(seconds), 0)
	@warning_ignore("integer_division")
	return "%d:%02d" % [whole / 60, whole % 60]

## Whether `economy` cannot pay the `resource` part of `cost`.
static func is_short(cost: Dictionary, economy: Dictionary, resource: String) -> bool:
	return not economy.is_empty() and int(cost.get(resource, 0)) > int(economy.get(resource, 0))
