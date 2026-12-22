#!/usr/bin/env bash
# Export ORG_ROOT (the org root of this repository's main clone) and WS_ROOT
# (this workspace checkout, linked worktrees included).
_root_ws=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." && pwd)
_root_common=$(git -C "$_root_ws" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
_root_main=$_root_ws
if [ -n "$_root_common" ] && [ -d "$_root_common" ]; then
    _root_main=$(CDPATH='' cd -- "$(dirname -- "$_root_common")" && pwd)
fi
# A sibling design/ that outranks a missing one here means <org>/workspace.
if [ -d "$_root_main/../design" ] && [ ! -d "$_root_main/design" ]; then
    ORG_ROOT=$(CDPATH='' cd -- "$_root_main/.." && pwd)
else
    ORG_ROOT=$_root_main
fi
WS_ROOT=$_root_ws
export ORG_ROOT WS_ROOT
unset _root_ws _root_common _root_main
