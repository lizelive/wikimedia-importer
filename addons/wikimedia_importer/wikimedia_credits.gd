@tool
class_name WikimediaCredits
extends RefCounted

## Runtime + editor helpers for reading the credit / licensing metadata that the
## Wikimedia importer embeds on each imported texture, and for exporting a
## project-wide attribution file so you can honour licence terms in one place.
##
## Every texture imported from a ".wikimedia" descriptor carries its credits
## under the resource metadata key "wikimedia_credit":
##
##   var tex := load("res://art/portrait.wikimedia")
##   print(WikimediaCredits.attribution(tex))
##   var c := WikimediaCredits.of(tex)
##   print(c["license_short_name"], " / ", c["artist"])

const META_KEY := "wikimedia_credit"


## Return the credit Dictionary embedded on [param tex], or an empty Dictionary.
static func of(tex: Object) -> Dictionary:
	if tex is Resource and (tex as Resource).has_meta(META_KEY):
		var v: Variant = (tex as Resource).get_meta(META_KEY)
		if v is Dictionary:
			return v
	return {}


## Return the one-line recommended attribution string for [param tex], or "".
static func attribution(tex: Object) -> String:
	return String(of(tex).get("attribution", ""))


## Return true if the licence requires attribution when the asset is used.
static func requires_attribution(tex: Object) -> bool:
	return bool(of(tex).get("attribution_required", false))


## Format a credit Dictionary as a readable multi-line block.
static func format(credit: Dictionary) -> String:
	if credit.is_empty():
		return "(no Wikimedia credit metadata)"
	var lines := PackedStringArray()
	lines.append(String(credit.get("title", "(untitled)")))
	_kv(lines, "Author", credit.get("artist", ""))
	_kv(lines, "Licence", credit.get("license_short_name", ""))
	_kv(lines, "Licence URL", credit.get("license_url", ""))
	_kv(lines, "Usage terms", credit.get("usage_terms", ""))
	_kv(lines, "Credit line", credit.get("credit_line", ""))
	_kv(lines, "Attribution required", "yes" if credit.get("attribution_required", false) else "no")
	_kv(lines, "Source", credit.get("descriptionurl", ""))
	_kv(lines, "SHA-1", credit.get("sha1", ""))
	return "\n".join(lines)


static func _kv(lines: PackedStringArray, key: String, value: Variant) -> void:
	var s := String(value).strip_edges()
	if not s.is_empty():
		lines.append("  %s: %s" % [key, s])


## Recursively find every ".wikimedia" descriptor under [param root].
static func find_descriptors(root: String = "res://") -> PackedStringArray:
	var found := PackedStringArray()
	_walk(root, found)
	found.sort()
	return found


static func _walk(dir_path: String, out: PackedStringArray) -> void:
	var dir := DirAccess.open(dir_path)
	if dir == null:
		return
	dir.list_dir_begin()
	while true:
		var name := dir.get_next()
		if name.is_empty():
			break
		if name.begins_with("."):
			continue
		var full := dir_path.path_join(name)
		if dir.current_is_dir():
			if name == "addons" and dir_path == "res://":
				continue  # skip the plugin's own tree
			_walk(full, out)
		elif name.get_extension().to_lower() == "wikimedia":
			out.append(full)
	dir.list_dir_end()


## Load each descriptor's imported texture and collect its credit Dictionary.
## Returns an Array of { descriptor, credit } entries (editor / dev-build only,
## since raw descriptors are not shipped in exported games).
static func collect(root: String = "res://") -> Array:
	var out: Array = []
	for path in find_descriptors(root):
		var res := ResourceLoader.load(path)
		var credit := of(res)
		out.append({"descriptor": path, "credit": credit})
	return out


## Write a Markdown attribution file covering every Wikimedia asset in the
## project. Returns OK on success. Intended to be run from the editor.
static func export_markdown(out_path: String = "res://CREDITS.wikimedia.md", root: String = "res://") -> Error:
	var entries := collect(root)
	var md := PackedStringArray()
	md.append("# Wikimedia media credits")
	md.append("")
	md.append("This project uses the following media from Wikimedia. Please keep the")
	md.append("attributions below when distributing, as required by each licence.")
	md.append("")
	if entries.is_empty():
		md.append("_No Wikimedia assets found._")
	for e in entries:
		var c: Dictionary = e["credit"]
		md.append("## %s" % String(c.get("title", e["descriptor"])))
		md.append("")
		md.append("- Descriptor: `%s`" % e["descriptor"])
		if not String(c.get("artist", "")).is_empty():
			md.append("- Author: %s" % c["artist"])
		if not String(c.get("license_short_name", "")).is_empty():
			var lic := String(c["license_short_name"])
			if not String(c.get("license_url", "")).is_empty():
				lic = "[%s](%s)" % [lic, c["license_url"]]
			md.append("- Licence: %s" % lic)
		if not String(c.get("descriptionurl", "")).is_empty():
			md.append("- Source: %s" % c["descriptionurl"])
		if not String(c.get("attribution", "")).is_empty():
			md.append("- Attribution: %s" % c["attribution"])
		md.append("")
	var f := FileAccess.open(out_path, FileAccess.WRITE)
	if f == null:
		return FileAccess.get_open_error()
	f.store_string("\n".join(md))
	f.close()
	return OK
