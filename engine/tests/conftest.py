import logging
import sys
import types
from pathlib import Path

import pytest

ENGINE_DIR = Path(__file__).resolve().parents[1]
MODULES_DIR = ENGINE_DIR / "modules"

# Modules import their logger from `commons.logs`, which lives inside the
# engine binary. The tests provide a stand-in built on the standard library.
commons = types.ModuleType("commons")
commons_logs = types.ModuleType("commons.logs")
commons_logs.get_logger = logging.getLogger
commons.logs = commons_logs
sys.modules.setdefault("commons", commons)
sys.modules.setdefault("commons.logs", commons_logs)

sys.path.insert(0, str(MODULES_DIR))


@pytest.fixture
def modules_dir():
    return MODULES_DIR


@pytest.fixture
def workflows_dir():
    """Workflows the engine serves (customer id 'default')."""
    return ENGINE_DIR / "workflows" / "default"
