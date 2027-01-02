"""Shared Aqueous integration target; preparation tracks the latest upstream commit."""
import json
import subprocess
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
TARGET=json.loads((ROOT/"scripts/aqueous-target.json").read_text())
BRANCH=TARGET.get("branch") or TARGET.get("ref") or "master"
PREFIX=ROOT/TARGET["prefix"]


def latest_revision(source, branch=BRANCH):
    """Resolve the latest commit in a local Git checkout or bare cache."""
    source=Path(source)
    for ref in ("HEAD", f"refs/heads/{branch}", f"refs/remotes/origin/{branch}"):
        result=subprocess.run(["git","-C",str(source),"rev-parse","--verify","--quiet",ref+"^{commit}"],capture_output=True,text=True)
        if result.returncode==0 and result.stdout.strip():return result.stdout.strip()
    raise ValueError(f"{source} does not contain a {branch} commit; fetch it first")
