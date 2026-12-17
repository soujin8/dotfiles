---
name: agent-browser
description: Drive a real browser with the agent-browser CLI. Use for any browser task - opening and reading web pages, clicking and filling forms, logging in, extracting data, taking screenshots, checking a local web app's behavior or UI, debugging frontend issues, exploratory QA, and Electron apps.
allowed-tools: Bash(agent-browser:*)
---

Run `agent-browser skills get core` and follow the guide it prints. The guide comes from the installed
CLI, so it matches that version; do not rely on a cached copy.

Load more only when needed: `agent-browser skills get core --ref <name>` for one reference, and
`agent-browser skills list` for task-specific skills such as `dogfood` or `electron`.

If the command is missing, tell the user to install it with `npm i -g agent-browser && agent-browser install`.
