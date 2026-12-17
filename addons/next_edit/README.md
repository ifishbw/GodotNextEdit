# Next Edit for Godot

Next-edit suggestions in Godot's script editor, from a model running on your own
machine. Like Cursor's Tab, the plugin predicts the next change near your cursor:
rename a variable and it offers to rename the other usages, add a parameter and it
updates the call sites. Press `Tab` to jump to the edit and `Tab` again to accept it.

Free and offline: no account, no API key, and nothing leaves your computer. Requires
Godot 4.7. It is an editor plugin only; nothing is added to exported games.

## Quick start

1. Enable the plugin in *Project → Project Settings → Plugins → Next Edit*.
2. Install [Ollama](https://ollama.com/download) and pull the default model:

   ```sh
   ollama pull hf.co/sweepai/sweep-next-edit-1.5B
   ```

   On Windows, `setup_ollama.ps1` in this folder does both steps.
3. Make sure Ollama is running, then open a script and start editing. The status
   button at the top right of the editor shows the connection state and lets you
   switch model profiles.

## Keys

| Key | Action |
| --- | --- |
| `Tab` | Accept the suggestion (jump to it first if it is further away) |
| `Ctrl+→` | Accept the next word |
| `Esc` | Dismiss the suggestion |
| `Alt+\` | Ask for a suggestion now |

All keys can be changed in *Editor Settings → Next Edit → Keys*.

## More

The full guide covers bigger models, llama.cpp and LM Studio, every setting, and how
the context and the checks for made-up calls work:
<https://github.com/ifishbw/GodotNextEdit>

Licensed under GPL-3.0-or-later; see `LICENSE` in this folder. The license covers the
plugin only, not your game.
