# Contributing to roc-star

The complete contributor guide is maintained as the
[development chapter](docs/development.adoc) of the roc-star manual. It covers
the toolchain, native inputs, ABI glue, validation, documentation, packaging,
release candidates, stable releases, and design constraints.

Use issues for ordinary bugs and design discussion, and pull requests for
changes. A change that adds or alters something a user relies on needs a check
of that promise in `tests/behaviours.json`, and a bug fix needs a test that
fails without it: see
[Test what a command promises](docs/development.adoc#behaviour-tests). Update
public examples or interface documentation when behavior changes. Follow
[SECURITY.md](SECURITY.md) for suspected vulnerabilities.

Install Nix and the Blueprint version named in [Blueprint.roc](Blueprint.roc).
Blueprint provides Roc 0.1.0 and the documentation renderer. Run the repository
checks and build the manual and API reference with the same tools as CI.

```sh
blueprint run check
blueprint run docs
```

Windows needs Git for Windows in place of Nix, and `check` does not complete
there yet: the development chapter says which tasks do.
