# Source this file:  source env.sh
# Expects OSS_CAD_SUITE to point at the OSS CAD Suite folder (the one with bin/).
# We only put bin/ on PATH and do not source the suite's own "environment" script,
# because that would replace python3 with the suite's bundled interpreter.

if [ -z "${OSS_CAD_SUITE:-}" ]; then
    echo "env.sh: set OSS_CAD_SUITE to your oss-cad-suite folder first" >&2
    return 1 2>/dev/null || exit 1
fi

export PATH="$OSS_CAD_SUITE/bin:$PATH"

# Works in both bash and zsh (zsh has no BASH_SOURCE).
if [ -n "${ZSH_VERSION:-}" ]; then
    eval '_dd_src=${(%):-%x}'
else
    _dd_src="${BASH_SOURCE[0]}"
fi
_dd_root="$(cd "$(dirname "$_dd_src")" && pwd)"
unset _dd_src
if [ -f "$_dd_root/.venv/bin/activate" ]; then
    . "$_dd_root/.venv/bin/activate"
fi
unset _dd_root
