# Wikimedia Importer for Godot

Reference media hosted on **Wikimedia Commons** (or any MediaWiki wiki) as Godot
assets — UI textures, 3D textures, sprites — **without committing the binaries to
your repository**. You commit a tiny text descriptor; the importer fetches the
image on demand, verifies it, caches it, and hands you a normal `Texture2D` with
the artwork's **credit and licensing metadata attached**.

> Built for Godot **4.7** (GL Compatibility / Forward / Mobile all fine — the
> importer produces a portable, cross-platform texture).

---

## Why this exists

Wikimedia hosts millions of freely-licensed images. Checking a 5 MB JPEG into
git bloats your history forever. With this addon:

* **Commit** `portrait.wikimedia` (a ~100-byte JSON file).
* On import, the real image is downloaded into Godot's **git-ignored** import
  cache (`.godot/`) and a `user://` blob cache — never into your tracked tree.
* A teammate who clones the repo just opens the project; the image is fetched
  once on their machine and cached.

## What it does for you

* Resolves a Commons/MediaWiki file to its binary URL via the official API.
* Optionally **pins a specific `oldid`** (a File-page revision) so everyone gets
  the exact same image bytes, forever — reproducible builds.
* **Verifies the SHA-1** of every downloaded byte against what the API reports.
  Corrupt or tampered data is rejected, never imported.
* Extracts **author, licence, licence URL, usage terms, credit line,
  attribution-required flag** and a ready-to-use one-line attribution string.
* Is a **good API citizen**: descriptive User-Agent, HTTPS only, serial requests
  with a polite delay, `maxlag`, and honours `429`/`503` + `Retry-After`.

---

## Install & enable

1. Copy `addons/wikimedia_importer/` into your project.
2. **Project → Project Settings → Plugins →** enable **“Wikimedia Importer”**.
3. Set a contact address so your requests are policy-compliant (see below).

### Set your contact (required by Wikimedia policy)

Wikimedia's [User-Agent policy](https://foundation.wikimedia.org/wiki/Policy:User-Agent_policy)
asks tools to identify themselves and provide a way to be contacted. After
enabling the plugin, set **one** of these in **Project Settings** (General tab,
search “wikimedia”):

* `wikimedia_importer/contact` — a URL or e-mail, e.g. `you@example.com`
  (recommended; it is appended to an auto-generated User-Agent), **or**
* `wikimedia_importer/user_agent` — a full custom User-Agent string.

The default User-Agent is derived from your project name + Godot version; adding
a contact is strongly encouraged for anything beyond casual use.

---

## Usage

### 1. Create a descriptor

Make a text file ending in **`.wikimedia`** anywhere in your project.

**JSON form** (recommended):

```json
{
    "file": "File:Sans-culottes en armes - Lesueur.jpg",
    "oldid": 1038890067,
    "wiki": "commons.wikimedia.org"
}
```

| Field   | Required | Meaning |
|---------|----------|---------|
| `file`  | yes      | The file title. `File:` prefix optional; underscores/spaces both fine. A full `https://…/wiki/File:…` URL also works. |
| `oldid` | no       | A **File-page revision id**. When set, you get the image version that was current at that revision — reproducible across machines and time. Omit for “always latest”. |
| `wiki`  | no       | MediaWiki host. Defaults to `commons.wikimedia.org`. Use e.g. `en.wikipedia.org` for files local to another wiki. |

**Shorthand form** — a single line is also accepted:

```
File:Sans-culottes en armes - Lesueur.jpg@1038890067
```

(The `@oldid` suffix is optional.)

> **Finding the `oldid`:** open the file page on Commons, click **View history**,
> and click a timestamp. The URL contains `&oldid=NNNNNNNNNN`.

### 2. Use the texture

The descriptor imports as a `Texture2D`. Use it like any other texture — drag it
onto a `TextureRect`, `Sprite2D`, a `StandardMaterial3D`'s albedo slot, or load
it in code:

```gdscript
var tex := load("res://art/portrait.wikimedia")  # -> Texture2D
$Sprite2D.texture = tex
```

### 3. Read the credits at runtime

Every imported texture carries its credit metadata:

```gdscript
var tex := load("res://art/portrait.wikimedia")

print(WikimediaCredits.attribution(tex))
# "Sans-culottes en armes - Lesueur" by Jean-Baptiste Lesueur … (Public domain) via Wikimedia Commons — https://…

if WikimediaCredits.requires_attribution(tex):
    show_credit_label(WikimediaCredits.attribution(tex))

var c := WikimediaCredits.of(tex)   # full Dictionary
print(c["artist"], c["license_short_name"], c["license_url"])
```

### 4. Export a project-wide credits file

Run this once (e.g. from an `EditorScript` or a `@tool` button) to generate a
Markdown file listing every Wikimedia asset and its attribution:

```gdscript
WikimediaCredits.export_markdown("res://CREDITS.wikimedia.md")
```

---

## Import options

Select a `.wikimedia` file in the FileSystem dock → **Import** tab:

| Option | Default | Notes |
|--------|---------|-------|
| **Compression** | Lossless | `Lossless` (PNG-quality), `Lossy` (smaller), or `Basis Universal` (GPU-compressed, best for 3D). |
| **Lossy Quality** | 0.8 | Only when Compression = Lossy / Basis Universal. |
| **Generate Mipmaps** | off | Turn on for 3D textures / anything scaled down. |
| **Embed Credits** | on | Attach credit metadata to the resource. |

Supported formats: **JPEG, PNG, WebP, SVG, TGA, BMP, KTX**.

---

## How it treats Wikimedia's servers

This addon follows the
[API:Etiquette](https://www.mediawiki.org/wiki/API:Etiquette) guidelines:

* **One request at a time**, with a minimum interval between them, shared across
  a whole reimport batch.
* **HTTPS** for every request.
* A **descriptive, contactable User-Agent**.
* Sends **`maxlag=5`** and backs off when replicas are lagging.
* Honours **HTTP 429 / 503** and the **`Retry-After`** header, with exponential
  backoff otherwise (up to 4 retries).
* **Caches aggressively**: the downloaded binary is stored in
  `user://wikimedia_importer_cache/` keyed by SHA-1 and reused on every reimport,
  so the heavy file is fetched **at most once per machine**.

### Offline / flaky networks

If Wikimedia can't be reached during a reimport but the file was fetched before,
the importer reuses the cached copy and warns instead of failing.

---

## ⚠️ Licensing is your responsibility

This tool retrieves licence information, but **you** must comply with each file's
licence when you ship. Many Commons files are public domain, but many are
CC-BY / CC-BY-SA and **require visible attribution** (and, for -SA, share-alike
terms). Use `WikimediaCredits.requires_attribution()` and the exported
`CREDITS` file to meet those obligations. Always double-check the licence on the
file's Commons page.

---

## Troubleshooting

| Symptom | Cause / fix |
|---------|-------------|
| Import error “does not exist on commons.wikimedia.org” | The file lives on another wiki — set `"wiki": "en.wikipedia.org"` (or wherever it's hosted). |
| “oldid … belongs to '…', not '…'” | The `oldid` is a revision of a *different* page. Copy the `oldid` from **that file's** history. |
| “SHA-1 mismatch” | The download was corrupted in transit; just reimport. It refuses to import bad bytes on purpose. |
| “unsupported or corrupt image data” | The file is a format Godot can't decode to an `Image` (e.g. GIF/TIFF). |
| Import fails offline with no cache | The image has never been fetched on this machine and Wikimedia is unreachable. Connect once to populate the cache. |

---

## Files

```
addons/wikimedia_importer/
├── plugin.cfg
├── plugin.gd                      # EditorPlugin: registers the importer + settings
├── wikimedia_texture_importer.gd  # EditorImportPlugin: thin editor glue (options + save)
├── wikimedia_baker.gd             # WikimediaBaker: descriptor -> texture core (engine-agnostic)
├── wikimedia_client.gd            # WikimediaClient: API etiquette, download, SHA-1, credits
└── wikimedia_credits.gd           # WikimediaCredits: runtime helpers + CREDITS export
```

`WikimediaClient` and `WikimediaBaker` are usable on their own (they have
`class_name`) if you want to fetch media at runtime rather than at import time.
The heavy lifting lives in `WikimediaBaker` so it can be unit-tested without the
editor; `WikimediaTextureImporter` is only the editor-facing shell.
