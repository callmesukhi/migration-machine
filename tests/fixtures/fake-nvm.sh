# Fake nvm for the lifecycle tests: nvm is a shell function, so a script that
# defines one and records its calls stands in for the real nvm.sh.
nvm() { echo "nvm $*" >> "${FAKE_LOG:-/dev/null}"; }
