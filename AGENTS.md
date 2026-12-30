# Project instructions

Pearl is a Zig project. These instructions apply throughout the repository.

## Language policy

- Write all implementation code in Zig, including new features, application logic, utilities, and build tooling wherever possible.
- Use Zig for tests where appropriate. Python may be used for testing, test harnesses, and validation scripts as needed; do not use Python for application implementation.
- HTML, CSS, and JavaScript are allowed for design mockups and interactive prototypes. This exception does not change the Zig policy for production application code.
- Outside the testing and mockup exceptions above, use any other language only when absolutely necessary because a required platform, dependency, or integration cannot reasonably be supported in Zig.
- Keep non-Zig integration code minimal, limit it to the required integration boundary, and document why it is necessary.
- Existing code in another language is not a reason to introduce more of it. Prefer Zig for new implementation and changes whenever feasible.

## Test suites

- Whenever a test suite, Zig test target, or Python test entry point is added, register it in `scripts/test-suites.json` so `python3 scripts/test.py check-registry` passes. Use `scripts/test-exclusions.json` only for intentionally unrun manual, historical, or helper scripts, with a specific reason.

## Translation catalogs

- Do not commit `.pot` changes on feature branches. The `Translations` workflow regenerates all templates (and `src/i18n/aqueous_fields.zig`) on `main` after every merge and pushes the refresh as `github-actions[bot]`, so PRs stay code-only and merges never conflict on templates.
- If a merge of `main` conflicts in a `.pot` anyway (legacy branch), take either side to complete the merge — the bot regenerates the correct content from the merged sources. Never hand-merge template text.
- `zig build --build-file translations/build.zig extract` and `check-templates` remain available for local use, but CI no longer gates PRs on template freshness. Do not hand-edit generated `.pot` files or translator-owned `.po` files.
