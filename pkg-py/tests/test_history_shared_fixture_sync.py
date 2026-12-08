# The shared history fixtures in tests/shared/ are canonical; pkg-r keeps
# byte-identical copies (written only by `make r-sync-fixtures`).
# tests/check-shared-fixtures.sh (`make r-check-fixtures`) fails on drift. These
# tests pin its behavior against scratch directories, and assert the real
# checkout is in sync.

from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

import pytest

_REPO = Path(__file__).resolve().parents[2]
_SCRIPT = _REPO / "tests" / "check-shared-fixtures.sh"
_SHARED = _REPO / "tests" / "shared"
_R_FIXTURES = _REPO / "pkg-r" / "tests" / "testthat" / "fixtures"

pytestmark = pytest.mark.skipif(
    shutil.which("bash") is None, reason="bash is required for the sync check"
)


def _run(shared: Path, r_fixtures: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["bash", str(_SCRIPT), str(shared), str(r_fixtures)],
        capture_output=True,
        text=True,
        check=False,
    )


@pytest.fixture
def scratch(tmp_path: Path) -> tuple[Path, Path]:
    shared = tmp_path / "shared"
    r_fixtures = tmp_path / "r"
    shared.mkdir()
    r_fixtures.mkdir()
    for name in ("history-a-matrix.json", "history-b-matrix.json"):
        (shared / name).write_text(f'{{"name": "{name}"}}\n')
        shutil.copy(shared / name, r_fixtures / name)
    return shared, r_fixtures


def test_sync_check_passes_when_copies_match(
    scratch: tuple[Path, Path],
) -> None:
    result = _run(*scratch)
    assert result.returncode == 0, result.stderr


def test_sync_check_ignores_r_only_fixtures(scratch: tuple[Path, Path]) -> None:
    shared, r_fixtures = scratch
    (r_fixtures / "tool-wire-protocol.json").write_text("{}\n")
    assert _run(shared, r_fixtures).returncode == 0


def test_sync_check_fails_on_drifted_copy(scratch: tuple[Path, Path]) -> None:
    shared, r_fixtures = scratch
    (r_fixtures / "history-a-matrix.json").write_text('{"name": "edited"}\n')
    result = _run(shared, r_fixtures)
    assert result.returncode != 0
    assert "DRIFT" in result.stderr
    assert "history-a-matrix.json" in result.stderr
    assert "make r-sync-fixtures" in result.stderr


def test_sync_check_fails_on_missing_copy(scratch: tuple[Path, Path]) -> None:
    shared, r_fixtures = scratch
    (r_fixtures / "history-b-matrix.json").unlink()
    result = _run(shared, r_fixtures)
    assert result.returncode != 0
    assert "MISSING" in result.stderr
    assert "make r-sync-fixtures" in result.stderr


def test_sync_check_fails_on_unsourced_r_copy(
    scratch: tuple[Path, Path],
) -> None:
    shared, r_fixtures = scratch
    (r_fixtures / "history-stale-matrix.json").write_text("{}\n")
    result = _run(shared, r_fixtures)
    assert result.returncode != 0
    assert "ORPHAN" in result.stderr
    assert "history-stale-matrix.json" in result.stderr


def test_shared_fixtures_are_synced_into_pkg_r() -> None:
    result = _run(_SHARED, _R_FIXTURES)
    assert result.returncode == 0, result.stderr
