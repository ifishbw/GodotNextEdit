# Changelog

## 0.1.0 (2026-12-12)

First public release.

- Next-edit suggestions in the script editor: ghost text, a diff box for edits, Tab to accept or jump, Ctrl+Right to accept a word, Esc to dismiss, Alt+\ to ask now.
- Local models through Ollama or any OpenAI-compatible server: Sweep Next-Edit 1.5B, Sweep Next-Edit v2 7B, Zeta 2.1. Each uses the prompt format it was trained on.
- Context: related scripts, the scene tree, recent edits across files.
- Hides suggestions that call functions, members, nodes or signals that don't exist.
- Model profiles, switched from the status button.
- Experimental Claude API backend.
