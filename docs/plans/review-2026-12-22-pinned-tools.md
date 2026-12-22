# Neon review brief: v0.5.17 pinned tools, spec rev 1

**Status:** review brief, 2026-12-22
**Repo / branch:** `lib-foundation`, `release/v0.5.16`, read only
**Intent approval words:** "next review just go to fable/neo and send intents back to me. this does not need to ask approval" (operator, 2026-12-15, standing rule for reviews)
**Intent approved:** operator, 2026-12-15
**Intent:** An independent reviewer looks for a way that a file different from its pin is installed or passes the check, a way that a failed install breaks a working tool, or a part that cannot be built, before anything is built.
**Reviewer role:** blind, read-only; do not read other review briefs

## Task

Review `docs/plans/v0.5.17-pinned-tool-install-and-upgrade.md` against the code at the branch head. Put a time limit on every probe; install nothing. Answer:

1. Can a wrong file be installed or pass `_pinned_tool_verify`? Look at archive listing against extraction (`tar` on macOS and GNU `tar`, bash 3.2),
   links, names with spaces, `curl` redirects to `http`, a pins file that a hostile project controls, and the manifest format.
2. Is the replace step safe when it is interrupted, when two installs run, and when a lock is left behind?
3. Are the exit codes complete and different enough for a consumer to act on?
4. Is `_pinned_tool_propose` right for GitHub and Hugging Face (rate limits, tags that are not versions, more than one page, missing digest)?
5. Does each must_not have a test that fails without the change? Can every named test run in a sandbox without a network and on Ubuntu CI?
6. What does the spec leave open so that a worker must guess?

Report only findings that make the spec wrong, unsafe or not buildable, each with section, file:line and a way to show it.
Write the review as your final message.

## Files

Read only; the review writes nothing.

- `docs/plans/v0.5.17-pinned-tool-install-and-upgrade.md`
