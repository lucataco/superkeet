# Agent Guide

Run `scripts/check.sh` before you call a change done. It runs lint, the debug and
release builds, the Swift tests and the script tests, exactly as CI does;
`scripts/check.sh lint test` runs a subset. Lint and `RepositoryConventionTests`
carry the coding conventions and say what to change when they fail.
