## Summary

<!-- Briefly describe what this PR changes and why. -->

## Verification

- [ ] `bash -n scripts/*.sh` passes
- [ ] `./scripts/test.sh` passes (`CheckYoSelfCoreTests` + `CheckYoSelfRuntimeTests`)
- [ ] `./scripts/bundle.sh --allow-adhoc --allow-dirty` builds cleanly
- [ ] `./scripts/verify-release.sh --ci --allow-adhoc` passes all checks (thin `arm64`, Hardened Runtime, camera-only entitlement, 0 network frameworks & 0 `CoreMotion`, 0 host-home path leaks)
- [ ] No unmeasured performance, RAM, CPU, or power claims introduced in docs or UI copy

## Notes for Reviewers

<!-- Hardware tested (chip + macOS version), screenshots for UI changes, or follow-up items. -->
