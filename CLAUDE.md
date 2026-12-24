# Git

Commit directly on the main branch, `main`. Don't create feature branches.
Always push commits upstream (`git push origin main`) right after committing.
GitHub Actions runs the tests on every push (.github/workflows/tests.yml):
check that the run passes.

# Build

After each change to the app, rebuild and reinstall it: `macos/build-app.sh --install`
(replaces /Applications/Merlin.app).
