# Next Edit for Godot

![Next Edit for Godot](docs/thumbnail.png)

**Next-edit suggestions in Godot's script editor, from a model running on your own
machine.** It's like Cursor's Tab: the plugin doesn't only complete at the cursor, it
predicts the **next change near it**. Rename a variable and it offers to rename the
other usages. Add a parameter and it updates the call sites. Add a constant and it
offers to use it further down, with **Tab to jump** there.

- Runs offline on open-weights models ([Sweep Next-Edit](https://huggingface.co/sweepai/sweep-next-edit-1.5B),
  [Zeta 2.1](https://huggingface.co/zed-industries/zeta-2.1)) through [Ollama](https://ollama.com)
  or any OpenAI-compatible server (llama.cpp's `llama-server`, LM Studio, ...).
- Free: no account, no API key, nothing leaves your computer.
- Requires **Godot 4.7** (tested on 4.7.2, Windows 11; macOS and Linux should work but are untested).
  An editor plugin only: nothing is added to exported games.

## Install

1. **Get the plugin**, by one of:
   - In Godot: **AssetLib** tab → search *Next Edit* → Download → Install.
   - From the [Godot Asset Store](https://store.godotengine.org) or the
     [Releases](https://github.com/ifishbw/GodotNextEdit/releases) page: unzip so that
     `addons/next_edit/` sits in your project folder.
   - From source: copy `addons/next_edit` from this repository into your project.
2. **Enable it** in *Project → Project Settings → Plugins → Next Edit*.
3. **Start a model server** (next section). Until one is running, the status button at
   the top right of the editor shows the connection error.

## Set up a model

You need [Ollama](https://ollama.com/download) (Windows, macOS, Linux) and one model.
The default, Sweep Next-Edit 1.5B, needs about 2 GB of VRAM (it also runs on a CPU, slowly):

```sh
ollama pull hf.co/sweepai/sweep-next-edit-1.5B
```

Ollama has to be running: the tray/menu-bar app, or `ollama serve`.

On Windows, `addons/next_edit/setup_ollama.ps1` does both: it installs Ollama with
winget if it's missing, then pulls the model.

```powershell
powershell -ExecutionPolicy Bypass -File addons/next_edit/setup_ollama.ps1
```

Open a script and start editing. The first request loads the model (about 1 s); after
that a suggestion takes about 0.3–0.9 s on an RTX 3060 Ti.

### Bigger models

Pick a profile from the status button's menu. Each model uses the prompt format it was
trained on.

| Profile | Model (Ollama name) | VRAM | Typical suggestion |
| --- | --- | --- | --- |
| Sweep 1.5B (local) | `hf.co/sweepai/sweep-next-edit-1.5B` | 1.9 GB | 0.7 s |
| Sweep 2 7B (local) | `hf.co/henrik3/sweep-next-edit-v2-7B-GGUF:Q4_K_M` | 5.0 GB (6k context) | 0.8 s |
| Zeta 2.1 (local) | `hf.co/mradermacher/zeta-2.1-i1-GGUF:Q3_K_M` | 4.8 GB (4.8k context) | 1.1 s |

Speeds were measured on an RTX 3060 Ti with nothing else using the GPU. A running game
or a second editor can make them several times slower. Pull a model once with
`ollama pull <name>`. Switching profiles unloads the previous Ollama model, so only
one sits in VRAM.

- **Sweep 2 7B** ([model card](https://huggingface.co/sweepai/sweep-next-edit-v2-7B))
  changes only the lines that need it, where Sweep 1.5B sometimes rewrites a whole block.
  It only rewrites from the cursor line down, unless you just edited above the cursor.
- **Zeta 2.1** ([model card](https://huggingface.co/zed-industries/zeta-2.1)) is Zed's
  model, with Zed's "multi-region" prompt. It is more conservative than Sweep: when
  unsure it suggests nothing.
- Bigger quantizations (Q4/Q5) are more accurate but don't fit in 5 GB. To try one,
  pull it and change **Server → Model** in that profile.

### Using llama.cpp or LM Studio instead of Ollama

```sh
llama-server -hf sweepai/sweep-next-edit-1.5B --port 8000 -c 8192
```

Then in *Editor Settings → Next Edit → Server* set **Backend** to *OpenAI-compatible*
and **Url** to `http://127.0.0.1:8000`.

## Keys

| Key | Action |
| --- | --- |
| `Tab` | Accept the suggestion. If it's further away, jump to it first; `Tab` again accepts |
| `Ctrl+→` | Accept the next word |
| `Esc` | Dismiss (that suggestion won't come back) |
| `Alt+\` | Ask for a suggestion now (also brings back a dismissed one) |

Keep typing the suggested text and the suggestion stays. After an accept it shows the
next edit in the chain, or asks for a new one. Every key can be changed in
*Editor Settings → Next Edit → Keys*.

How suggestions look: ghost text at the cursor, ghost lines for new lines, and for edits
the removed text in red with the new version in a box beside it.

The **status button** (`● Next Edit: <profile>`, top right) turns suggestions on and
off and switches profiles; hover it for latency and errors.

## What the model sees

Each request is filled with as much useful context as fits in the model's window:

1. **Related files**: scripts the current one references (`class_name` types it uses,
   autoloads, `preload`/`load`/`extends` paths), then scripts you edited or opened
   recently. Long files are cut down to their declarations.
2. **The scene tree** of a scene that uses the script, for `$NodePath`s and node types.
3. **The current file** around the cursor.
4. **Your recent changes** across all scripts, including accepted suggestions. This is
   what lets it follow through on a rename or a signature change.
5. **The lines around the cursor**, before your last change and now. The model rewrites
   them, and the plugin diffs the rewrite against the buffer to get the suggestion.

### Made-up calls are hidden

Small models sometimes call functions that don't exist. Before a suggestion is shown,
the plugin checks each new line against your scripts (unsaved buffers count) and
Godot's own classes. An edit is hidden when it:

- calls a method or uses a member that the type doesn't have: `health.take_damage()`
  when `HealthComponent` only has `damage()`, or `get_tree().change_scene()` (Godot 3 API)
- calls a function that isn't in the script, its base classes or GDScript's globals
- uses `$Path`, `%Name` or `get_node("Path")` for a node no scene using the script has
- emits or connects a signal that doesn't exist

It only flags what it can be sure of: typed variables, `@onready var x = $Node`,
`if body is Enemy:` blocks, `self`, autoloads, class names and engine singletons.
Untyped values are never flagged, and neither is code that was already in your file.
Turn it off with *Checks → Hide Unknown Calls*.

## Profiles

A profile is a named set of the Server, Prompt and Checks settings. The status menu
lists them: click one to switch. Changes you make in Editor Settings are saved to the
active profile, so each model keeps its own setup. **New profile from current
settings...** copies the active one. Profiles are shared by all projects and stored in
Godot's editor settings folder as `next_edit_profiles.json`
(`%APPDATA%\Godot` on Windows, `~/Library/Application Support/Godot` on macOS,
`~/.config/godot` on Linux).

## Settings (Editor Settings → Next Edit)

| Setting | Default | Notes |
| --- | --- | --- |
| General / Debounce Ms | 120 | delay after typing before a request |
| General / Trigger On Caret Move | on | also suggest when the caret changes line |
| General / Jump Distance Lines | 2 | edits further than this from the caret show "Tab to jump" |
| Server / Backend, Url, Model | Ollama, `127.0.0.1:11434`, `hf.co/sweepai/sweep-next-edit-1.5B` | |
| Server / Context Tokens | 8192 | prompt budget |
| Prompt / Format | Sweep 1.5B | the model's prompt format: Sweep 1.5B, Sweep 2 (7B), Zeta 2.1 |
| Prompt / Window Lines Above / Below | 10 / 10 | editable window around the cursor |
| Prompt / Lock Lines Above Cursor | -1 (off) | e.g. `2`: lines more than 2 above the cursor are kept as-is, for faster replies |
| Prompt / Max Related Files, Related File Max Chars, Include Scene Tree, Max Recent Diffs | 6, 3000, on, 6 | context budget |
| Prompt / Api Max Chars | 0 (off) | adds signature stubs of the classes the file uses, e.g. `8000` |
| Checks / Hide Unknown Calls | on | see *Made-up calls are hidden* |
| Debug / Log Requests | off | adds a *Next Edit* bottom panel with each prompt and output |

## Claude API backend (experimental)

There is also a backend for the Claude API, with a *Claude Haiku 5.5* profile. It has
only been tested against a local mock of the API, not the live service. It sends your
code to Anthropic and costs money per request. To try it, set
*Server → Anthropic Api Key* or the `ANTHROPIC_API_KEY` environment variable, and pick
the profile. Keys are never saved in profiles.

## Limits

- One caret, no selection. With several carets or a selection, no suggestions are requested.
- New lines show as an overlay over the lines below until you accept. Godot's editor
  has no virtual lines, so the plugin can't push the code down.
- When Godot's completion popup and a suggestion both show, `Tab` takes the suggestion
  and `Enter` takes the completion.
- Sweep 1.5B is small. It's good at following through on edits you started (renames,
  parameters, repeated patterns) and weaker at writing new logic from scratch.

## Development

```
addons/next_edit/   the plugin (the only folder shipped to the Asset Library/Store)
tests/              headless tests and model comparison scripts
scripts/, art/      a tiny demo game the tests run against
docs/               listing images
tools/              release packaging
```

Open the repository folder as a Godot project. Run the tests:

```sh
godot --headless --path . -s res://tests/test_core.gd
```

Compare models on the same sample edits (needs the model pulled in Ollama):

```sh
godot --headless --path . -s res://tests/compare_models.gd -- "Zeta 2.1 (local)"
```

The Claude backend is tested against a mock of the Messages API:

```sh
python tests/mock_anthropic.py /tmp/claude_request.json &
godot --headless --path . -s res://tests/test_claude_client.gd -- /tmp/claude_request.json
```

To build a release zip (only `addons/next_edit`, from the last commit):
`powershell -File tools/make_release.ps1` on Windows, or `tools/make_release.sh` on Linux and
macOS (it also checks the zip against the Asset Library/Store rules). Both write
`dist/next_edit-<version>.zip`. Steps for a release: bump `version` in
`addons/next_edit/plugin.cfg`, add a `CHANGELOG.md` section, commit, run the script, tag
`v<version>`, then fill in the forms using `docs/listing.md`.

Issues and pull requests are welcome.

## Credits

- Prompt formats: Sweep's [`run_model.py`](https://huggingface.co/sweepai/sweep-next-edit-1.5B/blob/main/run_model.py),
  Zed's Sweep integration (zed-industries/zed#51139), and Zed's `crates/zeta_prompt`
  for Zeta 2.1 (GPL-3.0-or-later; ported in `context.gd`).
- Ideas for the edit-history and partial-output handling come from
  [cursortab.nvim](https://github.com/cursortab/cursortab.nvim) (MIT).
- Much of this plugin was written with an AI coding assistant (Claude), then tested and
  reviewed by hand.

The models are not included. Sweep Next-Edit and Zeta 2.1 are Apache-2.0; see their
model cards.

## License

[GPL-3.0-or-later](LICENSE). Copyright (C) 2026 ifishbw.

The license covers the plugin itself. It doesn't apply to your game: the plugin runs
in the editor and isn't part of exported projects.
