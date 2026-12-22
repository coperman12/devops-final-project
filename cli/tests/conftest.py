import sys
from pathlib import Path

import pytest

CLI_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = CLI_DIR.parent
sys.path.insert(0, str(CLI_DIR))


@pytest.fixture
def engine_modules():
    """The real module manifests shipped with the engine."""
    return REPO_ROOT / "engine" / "modules"


@pytest.fixture
def samples_dir():
    return REPO_ROOT / "engine" / "workflows" / "default" / "samples"


@pytest.fixture
def workflows_dir():
    """Workflows the engine serves (customer id 'default')."""
    return REPO_ROOT / "engine" / "workflows" / "default"


@pytest.fixture
def fake_modules(tmp_path):
    """A minimal modules dir with one module and one method."""
    mod = tmp_path / "modules" / "demo"
    mod.mkdir(parents=True)
    (mod / "module.yaml").write_text(
        "name: demo\n"
        "class: Demo\n"
        "version: 1.0\n"
        "author: test\n"
        "methods:\n"
        "  - name: send\n"
        "    arguments:\n"
        "      - name: message\n"
        "        type: string\n"
        "        required: true\n"
        "      - name: channel\n"
        "        type: string\n"
        "        required: false\n"
    )
    return tmp_path / "modules"
