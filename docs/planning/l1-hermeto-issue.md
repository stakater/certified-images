### cargo: prefetch fails when the root package inherits its version (`version.workspace = true`)

**What happens**

Prefetching a cargo project whose root `Cargo.toml` inherits its version from the workspace fails while generating the SBOM:

```
ValueError: Invalid purl: version argument must be a string: {'workspace': True}.
```

Seen with Hermeto 0.64.0, and the same code is in 0.65.1 and `main` (a7c3a30). Real-world example: vectordotdev/vector v0.63.0, whose root `Cargo.toml` has

```toml
[package]
name = "vector"
version.workspace = true

[workspace.package]
version = "0.63.0"
```

**Why**

`_resolve_main_package` in `hermeto/core/package_managers/cargo/resolver.py` reads `package.version` and falls back to `[workspace.package].version` only when the key is missing. With [version inheritance](https://doc.rust-lang.org/cargo/reference/workspaces.html#the-package-table), `version.workspace = true` (or `version = { workspace = true }`) parses as the table `{"workspace": true}`, which is passed to `PackageURL` as the version.

**Proposed fix**

Also fall back to the workspace version when `package.version` is a table, as Cargo does. If the package inherits from a workspace that is not in this `Cargo.toml`, the version stays `None`, as for a virtual workspace without one. A PR with the fix and three unit cases (dotted key, inline table, workspace elsewhere) follows.
