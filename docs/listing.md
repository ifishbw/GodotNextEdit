# Store listing (copy-paste for the submission forms)

## Godot Asset Library (godotengine.org/asset-library) – "Submit Assets"

- **Asset name:** Next Edit – local next-edit suggestions
- **Category:** Scripts (Addons)
- **Godot version:** 4.7
- **Version:** 0.1.0
- **Repository host:** GitHub
- **Repository URL:** https://github.com/ifishbw/GodotNextEdit
- **Issues URL:** https://github.com/ifishbw/GodotNextEdit/issues
- **Download commit:** the full hash of the pushed release commit (`git rev-parse HEAD`)
- **Icon URL:** https://raw.githubusercontent.com/ifishbw/GodotNextEdit/main/docs/icon.png
- **License:** GPLv3
- **Preview image:** https://raw.githubusercontent.com/ifishbw/GodotNextEdit/main/docs/thumbnail.png

## Godot Asset Store (store.godotengine.org) – "Upload Asset"

Rules checked against https://store.godotengine.org/guidelines/ (December 2026).

- **Name:** Next Edit
- **Type:** Addon
- **Summary:** Cursor-style next-edit suggestions in the script editor, from a model running on your own machine.
- **Description:** the text below.
- **Tags (at least 1, at most 10; none may be the asset name, and no singular/plural twins):**
  `AI`, `LLM`, `AI Assistant`, `GDScript`, `Editor Tool`, `Developer Tools`. These already exist in the
  Store; check the tag box's suggestions and reuse the existing spelling if it differs.
- **Upload:** `dist/next_edit-0.1.0.zip` from `tools/make_release.ps1` (or `tools/make_release.sh`).
  The script also checks the zip: only `addons/next_edit/`, with `LICENSE` and `README.md`
  inside, and no `.gitignore`/`.DS_Store`/`Thumbs.db`.
- **Minimum Godot version:** 4.7 (leave the maximum open or set 4.7.x)
- **Version changelog:** paste the matching section of `CHANGELOG.md`.
- **Thumbnail (must be 16:9):** `docs/thumbnail.png` (1280x720). See the thumbnail note below.
- **License:** GPL-3.0-or-later. The `LICENSE` file (with year and holder) ships inside the zip.
- **Repository / issues / documentation URL:** https://github.com/ifishbw/GodotNextEdit,
  https://github.com/ifishbw/GodotNextEdit/issues, https://github.com/ifishbw/GodotNextEdit#readme
- **AI disclosure (required):** Yes. Much of the plugin's code was written with an AI coding assistant
  (Claude, from Anthropic), then tested and reviewed by hand. No AI-generated images, audio or models are
  included. (If the thumbnail or icon did involve an AI tool, say so here: the Store requires it.)

**Thumbnail note.** The Store rejects fabricated screenshots and text-dominated images.
`docs/thumbnail.png` is a drawn illustration of the diff box, not a capture of the editor, and
carries a fair amount of text. Safer: replace it with a real, cropped 16:9 screenshot of the script
editor showing a suggestion (ghost text or the red/green diff box), with little or no added text.

## Description (plain text, both stores)

Next-edit suggestions in the script editor, from a model running on your own machine.

Like Cursor's Tab, it predicts the next change near your cursor, not just the rest of
the line. Rename a variable and it offers to rename the other usages; add a parameter
and it updates the call sites; Tab jumps to the next edit and Tab again accepts it.

- Free and offline: open-weights models (Sweep Next-Edit 1.5B / v2 7B, Zeta 2.1) via Ollama, llama.cpp or any OpenAI-compatible server. No account or API key.
- Ghost text and a diff box beside the line. Tab accept/jump, Ctrl+Right accept word, Esc dismiss, Alt+\ ask now. All keys rebindable.
- Context-aware: related scripts, autoloads, the scene tree and your recent edits.
- Hides suggestions that call functions, members, nodes or signals that don't exist.
- Model profiles you switch from the editor's title bar.

Setup: install Ollama, run `ollama pull hf.co/sweepai/sweep-next-edit-1.5B`, enable the
plugin. Needs about 2 GB of VRAM for the default model. Editor-only: nothing is added
to exported games.

Full guide: https://github.com/ifishbw/GodotNextEdit
