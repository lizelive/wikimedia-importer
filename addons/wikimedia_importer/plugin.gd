@tool
extends EditorPlugin

## Registers the Wikimedia texture importer and the project settings that let
## you set a policy-compliant User-Agent / contact address.

const WikimediaTextureImporter := preload("wikimedia_texture_importer.gd")

var _importer: EditorImportPlugin


func _enter_tree() -> void:
	_register_settings()
	_importer = WikimediaTextureImporter.new()
	add_import_plugin(_importer)


func _exit_tree() -> void:
	if _importer:
		remove_import_plugin(_importer)
		_importer = null


func _register_settings() -> void:
	_add_setting("wikimedia_importer/contact", "",
		TYPE_STRING, PROPERTY_HINT_NONE,
		"Contact URL or e-mail added to the Wikimedia User-Agent (recommended by policy).")
	_add_setting("wikimedia_importer/user_agent", "",
		TYPE_STRING, PROPERTY_HINT_NONE,
		"Full override for the Wikimedia User-Agent. Leave empty to auto-generate.")


func _add_setting(key: String, default_value: Variant, type: int, hint: int, hint_string: String) -> void:
	if not ProjectSettings.has_setting(key):
		ProjectSettings.set_setting(key, default_value)
	ProjectSettings.set_initial_value(key, default_value)
	ProjectSettings.add_property_info({
		"name": key,
		"type": type,
		"hint": hint,
		"hint_string": hint_string,
	})
	ProjectSettings.set_as_basic(key, true)
