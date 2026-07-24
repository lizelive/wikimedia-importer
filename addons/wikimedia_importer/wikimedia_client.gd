@tool
class_name WikimediaClient
extends RefCounted

## A polite, guideline-abiding client for the Wikimedia (MediaWiki) API.
##
## Handles everything needed to fetch a media file and its credit / licensing
## metadata from Wikimedia Commons (or any MediaWiki wiki), while respecting the
## Wikimedia API etiquette:
##   * a descriptive, contactable User-Agent (required by policy),
##   * HTTPS only,
##   * strictly serial requests with a minimum interval between them,
##   * `maxlag` so we back off when the servers are under load,
##   * honouring HTTP 429 / 503 and their `Retry-After` header,
##   * SHA-1 verification of every downloaded byte.
##
## See: https://www.mediawiki.org/wiki/API:Etiquette
##      https://foundation.wikimedia.org/wiki/Policy:User-Agent_policy

## Minimum wall-clock time between two consecutive network requests (ms).
## Wikimedia asks that we do not make requests in parallel and stay gentle.
var min_request_interval_msec: int = 350

## How many times to retry a request that fails transiently (429/503/maxlag/socket).
var max_retries: int = 4

## Base backoff used when the server does not send a Retry-After header (ms).
var backoff_base_msec: int = 1000

## Cap on any single backoff wait (ms), so we never hang the editor forever.
var backoff_max_msec: int = 30000

## Connection / read timeout for a single request (ms).
var request_timeout_msec: int = 30000

## The User-Agent sent with every request. Populated from project settings by
## default; policy REQUIRES this to identify the tool and a way to contact you.
var user_agent: String = ""

## Set to a Callable(String) to receive human-readable progress/log lines.
var logger: Callable = Callable()

const _API_MAXLAG := 5
const _MAX_HTTP_REDIRECTS := 5


func _init() -> void:
	if user_agent.is_empty():
		user_agent = build_default_user_agent()


## Build a descriptive User-Agent from project settings, honouring the optional
## overrides `wikimedia_importer/user_agent` and `wikimedia_importer/contact`.
static func build_default_user_agent() -> String:
	var override := _setting("wikimedia_importer/user_agent", "")
	if override is String and not (override as String).is_empty():
		return override
	var app_name := _setting("application/config/name", "GodotProject")
	if not (app_name is String) or (app_name as String).is_empty():
		app_name = "GodotProject"
	var contact := _setting("wikimedia_importer/contact", "")
	var contact_str := ""
	if contact is String and not (contact as String).is_empty():
		contact_str = "; %s" % contact
	return "%s-WikimediaImporter/1.0 (Godot %s; +https://github.com/godotengine/godot-wikimedia-importer%s)" % [
		_sanitize_ua(app_name), Engine.get_version_info().get("string", "4"), contact_str,
	]


static func _setting(key: String, fallback: Variant) -> Variant:
	if ProjectSettings.has_setting(key):
		return ProjectSettings.get_setting(key)
	return fallback


static func _sanitize_ua(s: String) -> String:
	# Keep the UA token to safe ASCII so we never emit an invalid header.
	var out := ""
	for i in s.length():
		var c := s[i]
		if c.is_valid_identifier() or "-._".contains(c) or (c >= "0" and c <= "9"):
			out += c
		elif c == " ":
			out += "-"
	if out.is_empty():
		out = "GodotProject"
	return out


func _log(msg: String) -> void:
	if logger.is_valid():
		logger.call(msg)


# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

## Resolve a file's binary URL + credit metadata.
##
## [param file_title] e.g. "File:Sans-culottes en armes - Lesueur.jpg" (the
##   "File:" prefix is optional and normalised).
## [param oldid] optional File-page revision id; when > 0 the returned binary is
##   the version that was current at that revision's timestamp (reproducible).
## [param wiki_host] the MediaWiki host, default "commons.wikimedia.org".
##
## Returns a Dictionary: { ok:bool, error:String, ... } where on success it also
## carries: url, sha1, mime, size, width, height, timestamp, descriptionurl,
## title, extmetadata (raw), credit (parsed Dictionary).
func resolve(file_title: String, oldid: int = 0, wiki_host: String = "commons.wikimedia.org") -> Dictionary:
	var title := normalize_title(file_title)
	if title.is_empty():
		return _fail("Empty file title.")

	var ii_query := {
		"action": "query",
		"format": "json",
		"formatversion": "2",
		"prop": "imageinfo",
		"titles": title,
		"redirects": "1",
		"iiprop": "url|sha1|mime|size|timestamp|user|extmetadata|mediatype",
		"iiextmetadatalanguage": "en",
		"iilimit": "1",
	}

	if oldid > 0:
		var ts := _resolve_oldid_timestamp(oldid, title, wiki_host)
		if not ts.ok:
			return ts.to_dict()
		# Ask for the file version that was current at (<=) that timestamp.
		ii_query["iistart"] = ts.value
		_log("Pinned oldid %d -> file version at %s" % [oldid, ts.value])

	var res := _api_get(wiki_host, ii_query)
	if not res.ok:
		return res.to_dict()

	var pages: Variant = _dig(res.value, ["query", "pages"])
	if not (pages is Array) or (pages as Array).is_empty():
		return _fail("No pages returned for '%s'." % title)
	var page: Dictionary = pages[0]
	if page.get("missing", false):
		return _fail("File '%s' does not exist on %s." % [title, wiki_host])
	var infos: Variant = page.get("imageinfo")
	if not (infos is Array) or (infos as Array).is_empty():
		return _fail("'%s' exists but has no image info (is it a media file?)." % title)
	var info: Dictionary = infos[0]

	var out := {
		"ok": true,
		"error": "",
		"title": page.get("title", title),
		"url": info.get("url", ""),
		"sha1": info.get("sha1", ""),
		"mime": info.get("mime", ""),
		"mediatype": info.get("mediatype", ""),
		"size": int(info.get("size", 0)),
		"width": int(info.get("width", 0)),
		"height": int(info.get("height", 0)),
		"timestamp": info.get("timestamp", ""),
		"uploader": info.get("user", ""),
		"descriptionurl": info.get("descriptionurl", ""),
		"extmetadata": info.get("extmetadata", {}),
		"wiki_host": wiki_host,
		"oldid": oldid,
	}
	if String(out["url"]).is_empty():
		return _fail("Resolved '%s' but no binary URL was returned." % title)
	out["credit"] = parse_credit(out)
	return out


## Download bytes from a Wikimedia URL, following redirects and (if provided)
## verifying the SHA-1 matches. Returns { ok, error, bytes:PackedByteArray }.
func download(url: String, expected_sha1: String = "") -> Dictionary:
	var res := _http_get_bytes(url, _MAX_HTTP_REDIRECTS)
	if not res.ok:
		return res.to_dict()
	var bytes: PackedByteArray = res.value
	if not expected_sha1.is_empty():
		var got := sha1_hex(bytes)
		if got != expected_sha1.to_lower():
			return _fail("SHA-1 mismatch: expected %s got %s (%d bytes) — refusing corrupt/tampered data." % [
				expected_sha1, got, bytes.size(),
			])
	_log("Downloaded %d bytes from %s" % [bytes.size(), url])
	return {"ok": true, "error": "", "bytes": bytes}


# ---------------------------------------------------------------------------
# Credit / licensing parsing
# ---------------------------------------------------------------------------

## Turn a resolved info Dictionary into a clean credit Dictionary. All HTML is
## stripped to readable plain text; raw HTML is preserved under *_html keys.
func parse_credit(info: Dictionary) -> Dictionary:
	var ext: Dictionary = info.get("extmetadata", {})
	# Prefer the human "ObjectName" (e.g. the artwork's name) over the raw
	# filename; fall back to the filename with its extension removed.
	var display_title := _ext_text(ext, "ObjectName")
	if display_title.is_empty():
		display_title = String(info.get("title", "")).trim_prefix("File:").get_basename()
	var credit := {
		"title": display_title,
		"artist": _ext_text(ext, "Artist"),
		"artist_html": _ext_raw(ext, "Artist"),
		"credit_line": _ext_text(ext, "Credit"),
		"license_short_name": _ext_text(ext, "LicenseShortName"),
		"license_url": _ext_text(ext, "LicenseUrl"),
		"license_id": _ext_text(ext, "License"),
		"usage_terms": _ext_text(ext, "UsageTerms"),
		"attribution_required": _ext_text(ext, "AttributionRequired").to_lower() == "true",
		"copyrighted": _ext_text(ext, "Copyrighted").to_lower() == "true",
		"restrictions": _ext_text(ext, "Restrictions"),
		"description": _ext_text(ext, "ImageDescription"),
		"attribution_text_from_commons": _ext_text(ext, "Attribution"),
		"uploader": info.get("uploader", ""),
		"descriptionurl": info.get("descriptionurl", ""),
		"sha1": info.get("sha1", ""),
		"timestamp": info.get("timestamp", ""),
		"source": "Wikimedia Commons" if String(info.get("wiki_host", "")).begins_with("commons") else String(info.get("wiki_host", "")),
	}
	credit["attribution"] = build_attribution(credit)
	return credit


## Build a single recommended attribution line from a parsed credit Dictionary.
func build_attribution(credit: Dictionary) -> String:
	if not String(credit.get("attribution_text_from_commons", "")).is_empty():
		return String(credit["attribution_text_from_commons"])
	var parts := PackedStringArray()
	var title := String(credit.get("title", ""))
	if not title.is_empty():
		parts.append("\"%s\"" % title)
	var artist := String(credit.get("artist", ""))
	if not artist.is_empty():
		parts.append("by %s" % artist)
	var lic := String(credit.get("license_short_name", ""))
	if not lic.is_empty():
		var lic_url := String(credit.get("license_url", ""))
		parts.append("(%s)" % lic if lic_url.is_empty() else "(%s, %s)" % [lic, lic_url])
	var src := String(credit.get("source", ""))
	if not src.is_empty():
		parts.append("via %s" % src)
	var line := " ".join(parts)
	var url := String(credit.get("descriptionurl", ""))
	if not url.is_empty():
		line = "%s — %s" % [line, url] if not line.is_empty() else url
	return line


# ---------------------------------------------------------------------------
# Static helpers (pure, unit-testable)
# ---------------------------------------------------------------------------

## Normalise a user-supplied file reference to a canonical "File:Name.ext" title.
static func normalize_title(raw: String) -> String:
	var t := raw.strip_edges()
	if t.is_empty():
		return ""
	# Accept a full description URL and extract the File: title from it.
	if t.begins_with("http://") or t.begins_with("https://"):
		var idx := t.find("/wiki/")
		if idx != -1:
			t = t.substr(idx + 6).uri_decode()
		else:
			# .../index.php?title=File:Foo&...
			var q := t.find("title=")
			if q != -1:
				t = t.substr(q + 6)
				var amp := t.find("&")
				if amp != -1:
					t = t.substr(0, amp)
				t = t.uri_decode()
	t = t.replace("_", " ").strip_edges()
	# Strip any (localised or not) File:/Image: namespace prefix, re-add canonical.
	var colon := t.find(":")
	if colon != -1:
		var ns := t.substr(0, colon).strip_edges().to_lower()
		if ns == "file" or ns == "image":
			t = t.substr(colon + 1).strip_edges()
	if t.is_empty():
		return ""
	# MediaWiki upper-cases the first letter of titles.
	t = t.substr(0, 1).to_upper() + t.substr(1)
	return "File:" + t


## Lower-case hex SHA-1 of a byte buffer.
static func sha1_hex(bytes: PackedByteArray) -> String:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA1)
	ctx.update(bytes)
	return ctx.finish().hex_encode()


## Strip HTML tags and unescape common entities, collapsing whitespace.
static func html_to_text(html: String) -> String:
	if html.is_empty():
		return ""
	var s := html
	# Drop <style>/<script> blocks entirely.
	s = _strip_block(s, "style")
	s = _strip_block(s, "script")
	# <br> and block-ish closers -> spaces before we remove tags.
	var re := RegEx.new()
	re.compile("(?i)<[^>]+>")
	s = re.sub(s, " ", true)
	s = _unescape_entities(s)
	# Collapse whitespace.
	var ws := RegEx.new()
	ws.compile("\\s+")
	s = ws.sub(s, " ", true)
	return s.strip_edges()


static func _strip_block(s: String, tag: String) -> String:
	var re := RegEx.new()
	re.compile("(?is)<%s.*?</%s>" % [tag, tag])
	return re.sub(s, " ", true)


static func _unescape_entities(s: String) -> String:
	var out := s
	var named := {
		"&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"",
		"&#39;": "'", "&apos;": "'", "&nbsp;": " ",
	}
	for k in named:
		out = out.replace(k, named[k])
	# Numeric entities &#NNN; and &#xHH;
	var re := RegEx.new()
	re.compile("&#(x?)([0-9A-Fa-f]+);")
	var result := ""
	var last := 0
	for m in re.search_all(out):
		result += out.substr(last, m.get_start() - last)
		var is_hex := not m.get_string(1).is_empty()
		var num := m.get_string(2)
		var code := num.hex_to_int() if is_hex else num.to_int()
		if code > 0:
			result += String.chr(code)
		last = m.get_end()
	result += out.substr(last)
	return result


# ---------------------------------------------------------------------------
# Internals
# ---------------------------------------------------------------------------

func _resolve_oldid_timestamp(oldid: int, expect_title: String, wiki_host: String) -> _R:
	var res := _api_get(wiki_host, {
		"action": "query",
		"format": "json",
		"formatversion": "2",
		"prop": "revisions",
		"revids": str(oldid),
		"rvprop": "timestamp|ids",
	})
	if not res.ok:
		return res
	var pages: Variant = _dig(res.value, ["query", "pages"])
	if not (pages is Array) or (pages as Array).is_empty():
		return _R.err("oldid %d not found on %s." % [oldid, wiki_host])
	var page: Dictionary = pages[0]
	if page.get("missing", false) or not page.has("revisions"):
		return _R.err("Revision id %d does not exist on %s." % [oldid, wiki_host])
	var got_title := String(page.get("title", ""))
	if normalize_title(got_title) != expect_title:
		return _R.err("oldid %d belongs to '%s', not '%s'. Check the revision id and wiki." % [
			oldid, got_title, expect_title,
		])
	var revs: Array = page.get("revisions", [])
	if revs.is_empty():
		return _R.err("oldid %d returned no revision timestamp." % oldid)
	return _R.ok_val(String(revs[0].get("timestamp", "")))


static func _ext_raw(ext: Dictionary, key: String) -> String:
	var v: Variant = ext.get(key)
	if v is Dictionary:
		return String((v as Dictionary).get("value", ""))
	return ""


static func _ext_text(ext: Dictionary, key: String) -> String:
	return html_to_text(_ext_raw(ext, key))


static func _dig(v: Variant, path: Array) -> Variant:
	var cur := v
	for key in path:
		if cur is Dictionary and (cur as Dictionary).has(key):
			cur = cur[key]
		else:
			return null
	return cur


## Perform a single MediaWiki API GET with retry/backoff. Returns _R(value=JSON).
func _api_get(host: String, params: Dictionary) -> _R:
	params = params.duplicate()
	params["maxlag"] = str(_API_MAXLAG)
	var query := _encode_query(params)
	var path := "/w/api.php?" + query
	var attempt := 0
	while true:
		_throttle()
		var r := _http_request(host, 443, path)
		if r.ok:
			var text: String = (r.value as PackedByteArray).get_string_from_utf8()
			var data: Variant = JSON.parse_string(text)
			if data == null:
				return _R.err("Could not parse API response as JSON from %s." % host)
			# maxlag surfaces as an error object even with HTTP 200.
			if data is Dictionary and (data as Dictionary).has("error"):
				var e: Dictionary = data["error"]
				if String(e.get("code", "")) == "maxlag" and attempt < max_retries:
					var wait := r.retry_after_msec if r.retry_after_msec > 0 else _backoff(attempt)
					_log("Server lagged (maxlag); backing off %d ms" % wait)
					OS.delay_msec(wait)
					attempt += 1
					continue
				return _R.err("API error [%s]: %s" % [e.get("code", "?"), e.get("info", "")])
			return _R.ok_val(data)
		# Transient?
		if r.retryable and attempt < max_retries:
			var wait2 := r.retry_after_msec if r.retry_after_msec > 0 else _backoff(attempt)
			_log("Request failed (%s); retry %d/%d in %d ms" % [r.error, attempt + 1, max_retries, wait2])
			OS.delay_msec(wait2)
			attempt += 1
			continue
		return _R.err(r.error)
	return _R.err("unreachable")


## Download raw bytes from a full URL, following redirects, with retry/backoff.
func _http_get_bytes(url: String, redirects_left: int) -> _R:
	var u := _split_url(url)
	if not u.ok:
		return _R.err(u.error)
	var attempt := 0
	while true:
		_throttle()
		var r := _http_request(u.value["host"], u.value["port"], u.value["path"], u.value["use_tls"])
		if r.ok:
			return _R.ok_val(r.value)
		if r.redirect_location != "" and redirects_left > 0:
			var next := r.redirect_location
			if next.begins_with("/"):
				next = "%s://%s%s" % ["https" if u.value["use_tls"] else "http", u.value["host"], next]
			_log("Redirect -> %s" % next)
			return _http_get_bytes(next, redirects_left - 1)
		if r.retryable and attempt < max_retries:
			var wait := r.retry_after_msec if r.retry_after_msec > 0 else _backoff(attempt)
			_log("Download failed (%s); retry %d/%d in %d ms" % [r.error, attempt + 1, max_retries, wait])
			OS.delay_msec(wait)
			attempt += 1
			continue
		return _R.err(r.error)
	return _R.err("unreachable")


## Low-level single HTTP request. Returns _HttpResult-ish _R with extras.
func _http_request(host: String, port: int, path: String, use_tls: bool = true) -> _R:
	var http := HTTPClient.new()
	var err := http.connect_to_host(host, port, TLSOptions.client() if use_tls else null)
	if err != OK:
		return _R.transient("connect_to_host(%s) failed: %d" % [host, err])
	var deadline := Time.get_ticks_msec() + request_timeout_msec
	while http.get_status() == HTTPClient.STATUS_CONNECTING or http.get_status() == HTTPClient.STATUS_RESOLVING:
		http.poll()
		if Time.get_ticks_msec() > deadline:
			http.close()
			return _R.transient("Timed out connecting to %s." % host)
		OS.delay_msec(10)
	if http.get_status() != HTTPClient.STATUS_CONNECTED:
		http.close()
		return _R.transient("Could not connect to %s (status %d)." % [host, http.get_status()])

	var headers := PackedStringArray([
		"User-Agent: " + user_agent,
		"Accept: */*",
		"Accept-Encoding: identity",
	])
	err = http.request(HTTPClient.METHOD_GET, path, headers)
	if err != OK:
		http.close()
		return _R.transient("request() failed on %s: %d" % [host, err])
	while http.get_status() == HTTPClient.STATUS_REQUESTING:
		http.poll()
		if Time.get_ticks_msec() > deadline:
			http.close()
			return _R.transient("Timed out awaiting response from %s." % host)
		OS.delay_msec(10)

	if not http.has_response():
		http.close()
		return _R.transient("No response from %s." % host)

	var code := http.get_response_code()
	var resp_headers := http.get_response_headers_as_dictionary()
	var retry_after := _parse_retry_after(resp_headers)

	# Redirect handling (caller decides whether to follow).
	if code in [301, 302, 303, 307, 308]:
		var loc := _header_ci(resp_headers, "Location")
		http.close()
		var rr := _R.transient("HTTP %d redirect" % code)
		rr.redirect_location = loc
		rr.ok = false
		return rr

	# Read the body regardless, so error messages can include server text.
	var body := PackedByteArray()
	while http.get_status() == HTTPClient.STATUS_BODY:
		http.poll()
		var chunk := http.read_response_body_chunk()
		if chunk.is_empty():
			if Time.get_ticks_msec() > deadline:
				http.close()
				return _R.transient("Timed out reading body from %s." % host)
			OS.delay_msec(5)
		else:
			body.append_array(chunk)
	http.close()

	if code == 200:
		return _R.ok_val(body)
	if code == 429 or code == 503 or code >= 500:
		var t := _R.transient("HTTP %d from %s." % [code, host])
		t.retry_after_msec = retry_after
		return t
	# 4xx (except 429) are permanent.
	var snippet := body.get_string_from_utf8().substr(0, 200)
	return _R.err("HTTP %d from %s: %s" % [code, host, snippet.strip_edges()])


func _throttle() -> void:
	var now := Time.get_ticks_msec()
	var since := now - _last_request_msec
	if _last_request_msec > 0 and since < min_request_interval_msec:
		OS.delay_msec(min_request_interval_msec - since)
	_last_request_msec = Time.get_ticks_msec()


var _last_request_msec: int = 0


func _backoff(attempt: int) -> int:
	return mini(backoff_base_msec * (1 << attempt), backoff_max_msec)


static func _parse_retry_after(headers: Dictionary) -> int:
	var v := _header_ci(headers, "Retry-After")
	if v.is_empty():
		return 0
	if v.is_valid_int():
		return maxi(0, v.to_int()) * 1000
	return 0  # HTTP-date form is uncommon here; fall back to backoff.


static func _header_ci(headers: Dictionary, name: String) -> String:
	var lname := name.to_lower()
	for k in headers:
		if String(k).to_lower() == lname:
			return String(headers[k])
	return ""


static func _encode_query(params: Dictionary) -> String:
	var parts := PackedStringArray()
	for k in params:
		parts.append("%s=%s" % [String(k).uri_encode(), String(params[k]).uri_encode()])
	return "&".join(parts)


static func _split_url(url: String) -> _R:
	var use_tls := true
	var rest := ""
	if url.begins_with("https://"):
		rest = url.substr(8)
	elif url.begins_with("http://"):
		use_tls = false
		rest = url.substr(7)
	else:
		return _R.err("Unsupported URL scheme: %s" % url)
	var slash := rest.find("/")
	var authority := rest if slash == -1 else rest.substr(0, slash)
	var path := "/" if slash == -1 else rest.substr(slash)
	var port := 443 if use_tls else 80
	var host := authority
	var colon := authority.find(":")
	if colon != -1:
		host = authority.substr(0, colon)
		port = authority.substr(colon + 1).to_int()
	return _R.ok_val({"host": host, "port": port, "path": path, "use_tls": use_tls})


func _fail(msg: String) -> Dictionary:
	return {"ok": false, "error": msg}


# A tiny internal Result wrapper so we can carry retry metadata cleanly.
class _R:
	var ok: bool
	var error: String
	var value: Variant
	var retryable: bool = false
	var retry_after_msec: int = 0
	var redirect_location: String = ""

	static func ok_val(v: Variant) -> _R:
		var r := _R.new()
		r.ok = true
		r.value = v
		return r

	static func err(msg: String) -> _R:
		var r := _R.new()
		r.ok = false
		r.error = msg
		return r

	static func transient(msg: String) -> _R:
		var r := _R.new()
		r.ok = false
		r.error = msg
		r.retryable = true
		return r

	func to_dict() -> Dictionary:
		return {"ok": ok, "error": error}
