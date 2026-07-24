@tool
class_name WikimediaBaker
extends RefCounted

## The engine-agnostic core of the Wikimedia importer: turn a ".wikimedia"
## descriptor into a ready-to-save [Texture2D] plus its credit metadata.
##
## This lives outside [EditorImportPlugin] (which can only be instantiated by the
## editor) so the whole pipeline — descriptor parsing, resolving, caching, the
## offline fallback, decoding and texture building — is unit-testable on its own.
## A [WikimediaClient] is injected so tests can drive every branch deterministically.

const CACHE_ROOT := "user://wikimedia_importer_cache"

enum Compression { LOSSLESS, LOSSY, BASIS_UNIVERSAL }

var client: WikimediaClient


func _init(injected_client: WikimediaClient = null) -> void:
	client = injected_client if injected_client != null else WikimediaClient.new()


## Bake a descriptor into a texture. Returns:
##   { ok:bool, error:String, texture:Texture2D, credit:Dictionary, title:String,
##     ref:Dictionary, used_cache:bool, downloaded:bool }
func bake(source_file: String, options: Dictionary = {}) -> Dictionary:
	var d := read_descriptor(source_file)
	if not d.ok:
		return {"ok": false, "error": d.error}

	ensure_cache_dirs()
	var ref_path := "%s/refs/%s.json" % [CACHE_ROOT, descriptor_key(d)]

	# 1) Resolve (small API call). Fall back to a cached ref when offline.
	var info: Dictionary = client.resolve(d.file, d.oldid, d.wiki)
	var from_cache_ref := false
	if not info.get("ok", false):
		var cached_ref := load_json(ref_path)
		if cached_ref.has("sha1"):
			info = cached_ref
			from_cache_ref = true
		else:
			return {"ok": false, "error": info.get("error", "could not resolve file")}

	var sha1 := String(info.get("sha1", ""))
	var mime := String(info.get("mime", ""))
	var ext := ext_for(mime, d.file)
	var blob_path := "%s/blobs/%s.%s" % [CACHE_ROOT, sha1 if not sha1.is_empty() else descriptor_key(d), ext]

	# 2) Prefer the verified cache; only hit the network when we must.
	var bytes := PackedByteArray()
	var used_cache := false
	if FileAccess.file_exists(blob_path):
		var cached := FileAccess.get_file_as_bytes(blob_path)
		if sha1.is_empty() or WikimediaClient.sha1_hex(cached) == sha1:
			bytes = cached
			used_cache = true
	var downloaded := false
	if bytes.is_empty():
		if from_cache_ref:
			return {"ok": false, "error": "offline and no cached image bytes available"}
		var dl: Dictionary = client.download(String(info.get("url", "")), sha1)
		if not dl.get("ok", false):
			return {"ok": false, "error": dl.get("error", "download failed")}
		bytes = dl["bytes"]
		downloaded = true
		write_bytes(blob_path, bytes)

	# 3) Decode.
	var image := decode_image(bytes, mime, d.file)
	if image == null:
		return {"ok": false, "error": "unsupported or corrupt image data (mime '%s')" % mime}
	if bool(options.get("generate_mipmaps", false)):
		image.generate_mipmaps()

	# 4) Build a serialisable texture.
	var tex := _make_texture(image, options)

	# 5) Credits.
	var credit: Dictionary = info.get("credit", {})
	if credit.is_empty() and info.has("extmetadata"):
		credit = client.parse_credit(info)
	if bool(options.get("embed_credits", true)) and not credit.is_empty():
		tex.set_meta("wikimedia_credit", credit)
	var title := String(credit.get("title", info.get("title", d.file)))
	tex.resource_name = title

	# 6) Persist a ref for offline reuse + credit export.
	var ref := {
		"ok": true, "file": d.file, "oldid": d.oldid, "wiki": d.wiki,
		"title": info.get("title", ""), "url": info.get("url", ""),
		"sha1": sha1, "mime": mime, "timestamp": info.get("timestamp", ""),
		"descriptor": source_file, "credit": credit,
	}
	if not from_cache_ref:
		save_json(ref_path, ref)

	return {
		"ok": true, "error": "", "texture": tex, "credit": credit, "title": title,
		"ref": ref, "used_cache": used_cache, "downloaded": downloaded,
	}


func _make_texture(image: Image, options: Dictionary) -> PortableCompressedTexture2D:
	var tex := PortableCompressedTexture2D.new()
	tex.keep_compressed_buffer = true
	var quality := float(options.get("lossy_quality", 0.8))
	match int(options.get("compression", Compression.LOSSLESS)):
		Compression.LOSSY:
			tex.create_from_image(image, PortableCompressedTexture2D.COMPRESSION_MODE_LOSSY, false, quality)
		Compression.BASIS_UNIVERSAL:
			tex.create_from_image(image, PortableCompressedTexture2D.COMPRESSION_MODE_BASIS_UNIVERSAL, false, quality)
		_:
			tex.create_from_image(image, PortableCompressedTexture2D.COMPRESSION_MODE_LOSSLESS)
	return tex


# ---------------------------------------------------------------------------
# Descriptor
# ---------------------------------------------------------------------------

class Descriptor:
	var ok: bool = false
	var error: String = ""
	var file: String = ""
	var oldid: int = 0
	var wiki: String = "commons.wikimedia.org"


func read_descriptor(source_file: String) -> Descriptor:
	var d := Descriptor.new()
	if not FileAccess.file_exists(source_file):
		d.error = "descriptor not found: %s" % source_file
		return d
	var text := FileAccess.get_file_as_string(source_file).strip_edges()
	if text.is_empty():
		d.error = "descriptor is empty"
		return d
	if text.begins_with("{"):
		var parsed: Variant = JSON.parse_string(text)
		if not (parsed is Dictionary):
			d.error = "descriptor is not a valid JSON object"
			return d
		var obj: Dictionary = parsed
		d.file = String(obj.get("file", obj.get("title", "")))
		d.oldid = int(obj.get("oldid", 0))
		var wiki := String(obj.get("wiki", "")).strip_edges()
		if not wiki.is_empty():
			d.wiki = _normalize_host(wiki)
	else:
		var line := text.split("\n", false)[0].strip_edges()
		var at := line.rfind("@")
		if at != -1 and line.substr(at + 1).strip_edges().is_valid_int():
			d.oldid = line.substr(at + 1).strip_edges().to_int()
			line = line.substr(0, at).strip_edges()
		d.file = line
	if d.file.strip_edges().is_empty():
		d.error = "no 'file' specified in descriptor"
		return d
	d.ok = true
	return d


static func _normalize_host(wiki: String) -> String:
	var h := wiki.strip_edges().trim_prefix("https://").trim_prefix("http://")
	var slash := h.find("/")
	if slash != -1:
		h = h.substr(0, slash)
	return h


func descriptor_key(d: Descriptor) -> String:
	return ("%s|%s|%d" % [d.wiki, WikimediaClient.normalize_title(d.file), d.oldid]).sha256_text()


# ---------------------------------------------------------------------------
# Decoding
# ---------------------------------------------------------------------------

func decode_image(bytes: PackedByteArray, mime: String, filename: String) -> Image:
	var img := Image.new()
	for kind in decoder_order(mime, filename):
		var e: int = ERR_UNAVAILABLE
		match kind:
			"jpg": e = img.load_jpg_from_buffer(bytes)
			"png": e = img.load_png_from_buffer(bytes)
			"webp": e = img.load_webp_from_buffer(bytes)
			"svg": e = img.load_svg_from_buffer(bytes, 1.0)
			"tga": e = img.load_tga_from_buffer(bytes)
			"bmp": e = img.load_bmp_from_buffer(bytes)
			"ktx": e = img.load_ktx_from_buffer(bytes)
		if e == OK:
			return img
	return null


func decoder_order(mime: String, filename: String) -> PackedStringArray:
	var pref := ""
	match mime:
		"image/jpeg", "image/jpg": pref = "jpg"
		"image/png": pref = "png"
		"image/webp": pref = "webp"
		"image/svg+xml": pref = "svg"
		"image/x-tga", "image/tga": pref = "tga"
		"image/bmp", "image/x-ms-bmp": pref = "bmp"
		"image/ktx": pref = "ktx"
	if pref.is_empty():
		match filename.get_extension().to_lower():
			"jpg", "jpeg": pref = "jpg"
			"png": pref = "png"
			"webp": pref = "webp"
			"svg": pref = "svg"
			"tga": pref = "tga"
			"bmp": pref = "bmp"
			"ktx": pref = "ktx"
	var order := PackedStringArray()
	if not pref.is_empty():
		order.append(pref)
	for k in ["jpg", "png", "webp", "svg", "tga", "bmp", "ktx"]:
		if k != pref:
			order.append(k)
	return order


static func ext_for(mime: String, filename: String) -> String:
	match mime:
		"image/jpeg", "image/jpg": return "jpg"
		"image/png": return "png"
		"image/webp": return "webp"
		"image/svg+xml": return "svg"
		"image/gif": return "gif"
		"image/tiff": return "tiff"
		"image/bmp", "image/x-ms-bmp": return "bmp"
	var e := filename.get_extension().to_lower()
	return e if not e.is_empty() else "bin"


# ---------------------------------------------------------------------------
# Cache I/O
# ---------------------------------------------------------------------------

func ensure_cache_dirs() -> void:
	DirAccess.make_dir_recursive_absolute(CACHE_ROOT + "/blobs")
	DirAccess.make_dir_recursive_absolute(CACHE_ROOT + "/refs")


func write_bytes(path: String, bytes: PackedByteArray) -> void:
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		push_warning("[Wikimedia] could not write cache blob %s (%d)" % [path, FileAccess.get_open_error()])
		return
	f.store_buffer(bytes)
	f.close()


func save_json(path: String, data: Dictionary) -> void:
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return
	f.store_string(JSON.stringify(data, "\t"))
	f.close()


func load_json(path: String) -> Dictionary:
	if not FileAccess.file_exists(path):
		return {}
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	return parsed if parsed is Dictionary else {}
