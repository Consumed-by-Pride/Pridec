# CI: gates on every pass, a nightly x.x.x tag, a build per tag

## What is here

```
.github/workflows/ci.yml        # build + gates on main pushes and PRs
.github/workflows/release.yml   # on any x.x.x / v* tag: build + gates + GitHub Release
ci/bootstrap.sh                 # obtains the c3c 0.8.7 bootstrap for the build
ci/nightly.sh                   # after a green main run, tags the next x.x.x
ci/README.md                    # this file
```

## One-time setup

1. **Write permission for the tag/release jobs.**
   Settings → Actions → General → Workflow permissions →
   **Read and write permissions**. (The workflows also declare explicit
   `permissions:` blocks; this setting must not be more restrictive.)

2. **Bootstrap toolchain** (pick ONE; `ci/bootstrap.sh` tries them in order):
   - *Recommended:* from a machine with `gh` auth, once:
     ```
     gh release create bootstrap google_drive/c3-binaries.tar.gz \
       -t "c3c 0.8.7 bootstrap" \
       --notes "toolchain tarball consumed by ci/bootstrap.sh"
     ```
     (upload the ~49 MB file you already have; name the asset
     `c3-binaries.tar.gz`)
   - *Or* make the Google Drive copy shared as **Anyone with the link**
     (file id `1ksby81B_3pC3W5xnGo-DLgXH8_msB7p5`) — the script falls back
     to it.
   - *Or do nothing*: the script's default path downloads the official
     `c3lang/c3c v0.8.7` release from GitHub and normalizes its layout.

## What happens

```
push to main / PR
  └─ ci.yml: build pfrontc + air4, run gates
       gates: test-pfront-air4, test-pfront (hardening + parser depth guard), AIR make test,
              roundtrip, test-runtime; coverage reported, never blocking
       green + push to main
         └─ ci/nightly.sh tags the next x.x.x (first run: 0.1.0)
              └─ release.yml on that tag: rebuild + same gates
                   └─ GitHub Release "x.y.z" with
                        pridec-x.y.z-linux-x86_64.tar.gz   (pfrontc, air4,
                                                            pieparser,
                                                            BUILD_INFO,
                                                            coverage.txt)
                        pridec-x.y.z-linux-x86_64.tar.gz.sha256
```

- **Every tag = a new build** (`release.yml` matches `v*` and `[0-9]*`, so
  hand tags work too: `git tag 0.2.0 && git push origin 0.2.0`).
- **Every green main pass = a new nightly x.x.x tag**, which is what makes
  CI run for it.
- A tag whose release run fails stays tagged but unpublished — fix forward
  and tag the next number (or re-run the failed workflow).

## Notes

- The coverage number (e.g. `276/495`) is intentionally informational: the
  ladder must reach 495/495 before coverage can gate. Flip the
  `continue-on-error: true` on the coverage step in `ci.yml` once it does.
- Runner is `ubuntu-latest` (g++ ≥ 13 for the C++23 checker). A macOS leg
  can be added to the matrix later; binaries are currently linux-x86_64.
- `google_drive/` stays gitignored — the bootstrap never enters the repo.
