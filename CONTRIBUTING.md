# Contributing to Superkeet

```bash
git clone <repo-url> superkeet && cd superkeet
scripts/install_swiftlint.sh   # the pinned SwiftLint
scripts/check.sh               # lint, both builds, Swift tests, script tests: what CI runs
```

The lint rules and `RepositoryConventionTests` carry the code conventions; a
failure says what to change. `swift run` needs full Xcode
(`sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`) and a
`parakeet` engine: see `install.sh`, or set `PARAKEET_CLI_PATH`.

Report bugs with the GitHub issue templates.
