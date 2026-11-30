"""Static checks on the Debian package floors in the two Python runtime images.

Both Python runtime stages apply targeted Debian fixes for apt, zlib, and libzstd.
Version floors make the build fail instead of shipping an older version.

Regressions covered: the step being dropped, widened into a full upgrade (which would change
unrelated packages), losing a version check or the cleanup, or moving after the switch to the
unprivileged user (where apt cannot run).

These do NOT build an image: they prove the Dockerfiles say the right thing. Whether Debian
serves the fixed version, and Trivy's verdict, are checked by the CI image scan.
"""

from __future__ import annotations

import re
import shlex
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[3]
DOCKERFILES = ["Dockerfile", "frontend/streamlit/Dockerfile"]
FLOORS = {
    "apt": "3.0.4",
    "libapt-pkg7.0": "3.0.4",
    "zlib1g": "1:1.3.dfsg+really1.3.1-1+deb13u1",
    "libzstd1": "1.5.7+dfsg-1+deb13u1",
}


def _runtime_stage(dockerfile: str) -> str:
    """The runtime stage, with `\\`-continued lines joined, so each RUN is one line."""
    text = (ROOT / dockerfile).read_text(encoding="utf-8")
    runtime = text.split("AS runtime", 1)[1]
    return re.sub(r"\s*\\\n\s*", " ", runtime)


def _run_steps(runtime: str) -> list[str]:
    """The RUN instructions only (comments may mention commands the image must not run)."""
    return [line for line in runtime.splitlines() if line.startswith("RUN ")]


def _apt_step(runtime: str) -> str:
    steps = [step for step in _run_steps(runtime) if "apt-get" in step]
    assert len(steps) == 1, steps
    return steps[0]


@pytest.mark.parametrize("dockerfile", DOCKERFILES)
def test_the_runtime_stage_upgrades_only_the_required_packages(dockerfile: str) -> None:
    runtime = _runtime_stage(dockerfile)
    step = _apt_step(runtime)

    assert "apt-get update" in step
    install = next(part for part in step.split("&&") if "apt-get install" in part)
    args = shlex.split(install)
    assert set(args[args.index("--only-upgrade") + 1 :]) == set(FLOORS)
    # Never a blanket upgrade: it would replace unrelated packages of the base image.
    for blanket in ("apt-get upgrade", "apt-get dist-upgrade", "apt-get full-upgrade"):
        assert not any(blanket in run for run in _run_steps(runtime)), blanket


@pytest.mark.parametrize(("package", "floor"), FLOORS.items())
@pytest.mark.parametrize("dockerfile", DOCKERFILES)
def test_each_package_must_reach_the_floor(dockerfile: str, package: str, floor: str) -> None:
    step = _apt_step(_runtime_stage(dockerfile))

    installed = f"dpkg-query --show --showformat='${{Version}}' {package}"
    check = f'dpkg --compare-versions "$({installed})"'
    # Chained with `&&`, so a version below the floor fails the build.
    command = next(part.strip() for part in step.split("&&")[1:] if check in part)
    assert shlex.split(command)[-2:] == ["ge", floor]


@pytest.mark.parametrize("dockerfile", DOCKERFILES)
def test_the_package_lists_are_removed_after_the_checks(dockerfile: str) -> None:
    step = _apt_step(_runtime_stage(dockerfile))

    # The last command of the step, so it runs only after all version checks have passed.
    assert step.endswith("&& rm -rf /var/lib/apt/lists/*")


@pytest.mark.parametrize("dockerfile", DOCKERFILES)
def test_the_upgrade_runs_as_root_before_the_final_user(dockerfile: str) -> None:
    runtime = _runtime_stage(dockerfile)

    final_user = runtime.rindex("\nUSER ")
    assert runtime.index(_apt_step(runtime)) < final_user
    # The final user is not root.
    assert not re.match(r"USER (root|0)\b", runtime[final_user + 1 :])
