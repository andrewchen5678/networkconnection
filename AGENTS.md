- strict no backward compatibility no matter what

## Validation commands

Run these before reporting a task complete. All must exit clean.

After a change to `tone-server/`, from that folder:

```
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
```

After a change to the macOS app, from the repo root:

```
sh build.sh
```
