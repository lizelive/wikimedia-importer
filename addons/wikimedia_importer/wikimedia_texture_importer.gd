@tool
extends EditorImportPlugin

## Imports a ".wikimedia" descriptor file into a usable [Texture2D] by fetching
## the referenced media from Wikimedia. The (possibly large) binary is cached
## under "user://" and NEVER written into your project tree, so only the tiny
## text descriptor needs to be committed to version control.
##
## All real work lives in [WikimediaBaker]; this class is only the editor-side
## glue (import options + save). Credit / licensing metadata is embedded on the
## produced texture under the metadata key "wikimedia_credit" (see WikimediaCredits).

const WikimediaBakerScript := preload("wikimedia_baker.gd")

# Reused across every _import() call so the client's polite inter-request
# throttle spans a whole reimport batch, not just a single file.
var _baker: WikimediaBaker


func _baker_instance() -> WikimediaBaker:
	if _baker == null:
		_baker = WikimediaBakerScript.new()
		_baker.client.logger = func(m: String): print("[Wikimedia] ", m)
	return _baker


func _get_importer_name() -> String:
	return "wikimedia.texture"


func _get_visible_name() -> String:
	return "Wikimedia Texture"


func _get_recognized_extensions() -> PackedStringArray:
	return PackedStringArray(["wikimedia"])


func _get_save_extension() -> String:
	return "res"


func _get_resource_type() -> String:
	return "Texture2D"


func _get_priority() -> float:
	return 1.0


func _get_import_order() -> int:
	return 0


func _can_import_threaded() -> bool:
	return false


func _get_preset_count() -> int:
	return 1


func _get_preset_name(_preset_index: int) -> String:
	return "Default"


func _get_import_options(_path: String, _preset_index: int) -> Array[Dictionary]:
	return [
		{
			"name": "compression",
			"default_value": WikimediaBakerScript.Compression.LOSSLESS,
			"property_hint": PROPERTY_HINT_ENUM,
			"hint_string": "Lossless,Lossy,Basis Universal",
		},
		{
			"name": "lossy_quality",
			"default_value": 0.8,
			"property_hint": PROPERTY_HINT_RANGE,
			"hint_string": "0.0,1.0,0.01",
		},
		{"name": "generate_mipmaps", "default_value": false},
		{"name": "embed_credits", "default_value": true},
	]


func _get_option_visibility(_path: String, option_name: StringName, options: Dictionary) -> bool:
	if option_name == "lossy_quality":
		return int(options.get("compression", WikimediaBakerScript.Compression.LOSSLESS)) == WikimediaBakerScript.Compression.LOSSY
	return true


func _import(source_file: String, save_path: String, options: Dictionary,
		_platform_variants: Array[String], _gen_files: Array[String]) -> Error:
	var result := _baker_instance().bake(source_file, options)
	if not result.get("ok", false):
		push_error("[Wikimedia] %s: %s" % [source_file, result.get("error", "unknown error")])
		return ERR_CANT_ACQUIRE_RESOURCE
	if result.get("downloaded", false):
		print("[Wikimedia] Imported '%s' (downloaded)" % result.get("title", source_file))
	elif result.get("used_cache", false):
		print("[Wikimedia] Imported '%s' (from cache)" % result.get("title", source_file))
	var out_path := "%s.%s" % [save_path, _get_save_extension()]
	var err := ResourceSaver.save(result["texture"], out_path)
	if err != OK:
		push_error("[Wikimedia] %s: could not save imported texture (%d)." % [source_file, err])
	return err
