# Bug: a pinned_tools test is red on macOS, because `tar` packs `._` files into the test archive

**Status:** OPEN
**Priority:** P3 (test only)
**Introduced by:** `f8f07db`
**Should have been caught by:** offline test
**Introducing change reviewed:** yes (Neon)
**Waiting on:** operator decision — since 2026-12-25
**Prior art:** exact-slug search of `docs/bugs/` and `docs/issues/`: none

## Symptom

`scripts/tests/lib/pinned_tools.bats`, test `a wrong checksum installs nothing, keeps the old version and leaves no temporary file`, m4, macOS 27.3, 2026-12-25: line 137, `_pinned_tool_install` ends with 5, `fake: unsafe archive name`.

## Cause

The test packs its archive with `/usr/bin/tar`. On macOS that program can add a file `._<name>` for a file with extended attributes. The install refuses such a name, as it must. With `COPYFILE_DISABLE=1` in the environment the same test is green on the same computer. The product code is correct. A plain folder made outside bats got no `._` file, so the attribute comes from the place or the program of the test; which one is not known.

## Fix

`export COPYFILE_DISABLE=1` in `setup` of that test file. It covers every `tar -czf` there.

**Blocks:** lib-foundation under raptor (step 2 of raptor `docs/plans/lib-foundation-and-its-sync.md`).
