extends RefCounted

## Language choice and the sentences the bridge sends as template + values.
## English source text is the translation key (godot/i18n/strings.csv).

const LANGUAGES: Array[String] = ["en", "ja", "zh_TW"]
## Each language under its own name, so it needs no translation.
const NAMES := {"en": "English", "ja": "日本語", "zh_TW": "繁體中文"}
const SETTINGS_PATH := "user://settings.cfg"

## First launch: Japanese OS -> 日本語, any Chinese -> 繁體中文, else English.
static func locale_for_system(os_locale: String) -> String:
	if os_locale.begins_with("ja"):
		return "ja"
	if os_locale.begins_with("zh"):
		return "zh_TW"
	return "en"

## Only the launched game reads the saved choice and the OS language; smokes,
## the benchmark and e2e always run in English.
static func apply_startup_locale(launched_game: bool) -> void:
	var locale := "en"
	if launched_game:
		locale = saved_language()
		if locale.is_empty():
			locale = locale_for_system(OS.get_locale())
	TranslationServer.set_locale(locale)

static func saved_language() -> String:
	var config := ConfigFile.new()
	if config.load(SETTINGS_PATH) != OK:
		return ""
	var saved := str(config.get_value("ui", "language", ""))
	return saved if LANGUAGES.has(saved) else ""

static func choose(locale: String) -> void:
	TranslationServer.set_locale(locale)
	var config := ConfigFile.new()
	config.load(SETTINGS_PATH)
	config.set_value("ui", "language", locale)
	config.save(SETTINGS_PATH)

static func t(text: String, context := "") -> String:
	return str(TranslationServer.translate(text, context))

## A bridge `Message`: phrases of {template, context, args}, where an arg is
## text or another phrase.
static func render(message: Array) -> String:
	var text := ""
	for phrase in message:
		text += render_phrase(phrase)
	return text

static func render_phrase(phrase: Dictionary) -> String:
	var values := {}
	var args: Dictionary = phrase.get("args", {})
	for key in args:
		var value: Variant = args[key]
		values[key] = render_phrase(value) if value is Dictionary else str(value)
	return t(str(phrase.get("template", "")), str(phrase.get("context", ""))).format(values)
