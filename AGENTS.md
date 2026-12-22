# Documentation

- Follow the documentation editorial rule in `docs/development.adoc#documentation-policy`; keep guides focused on the current reader task.

# Acceptance criteria

- A change that adds or alters something a user relies on includes a check of that promise in `tests/behaviours.json`: a row, or a `without_row` entry that names a test. See `docs/development.adoc#behaviour-tests`.
- A bug fix includes a test that fails without the fix. Run it both ways and say so.
- Run `blueprint run check-promises`, and `blueprint run test-behaviours -- --row=ID` for the rows you touched.
- Do not mark a promise `untested`, weaken a row or raise a budget to make a check pass without saying so in the pull request.
