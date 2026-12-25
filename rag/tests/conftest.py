import hashlib
import math
import re
import sys
from pathlib import Path

import pytest

RAG_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(RAG_DIR))


class FakeLLM:
    """Deterministic stand-in for Bedrock: bag-of-words vectors, canned answers."""

    DIMENSIONS = 64

    def __init__(self):
        self.embedded = []
        self.prompts = []

    def embed(self, text):
        self.embedded.append(text)
        vector = [0.0] * self.DIMENSIONS
        for word in re.findall(r"[a-z]+", text.lower()):
            index = int(hashlib.md5(word.encode()).hexdigest(), 16) % self.DIMENSIONS
            vector[index] += 1.0
        norm = math.sqrt(sum(x * x for x in vector)) or 1.0
        return [x / norm for x in vector]

    def generate(self, system, prompt):
        self.prompts.append((system, prompt))
        return "canned answer"


class FakeStatus:
    def snapshot(self):
        return "- engine API probe (1 = up): 1\n- firing alerts: none"


@pytest.fixture
def llm():
    return FakeLLM()


@pytest.fixture
def status():
    return FakeStatus()


@pytest.fixture
def docs_dir(tmp_path):
    d = tmp_path / "docs"
    d.mkdir()
    (d / "docs__devops.md").write_text(
        "# DevOps lifecycle\nIntro text.\n\n"
        "## CD pipeline\nThe seyoawe-cd job runs Terraform and Ansible to deploy the engine.\n\n"
        "## Alert rules\nEngineDown fires when the API probe fails for 2 minutes.\n"
    )
    (d / "engine__workflows__default__hello_logger.yaml").write_text(
        "workflow:\n  name: hello_logger\n  steps:\n    - action: logger.Logger.run\n"
    )
    (d / "..data").mkdir()   # ConfigMap mounts add hidden entries
    return d


@pytest.fixture
def logs_dir(tmp_path):
    d = tmp_path / "logs"
    d.mkdir()
    (d / "logger.log").write_text(
        "[2026-12-25 20:19:57] [INFO] [logger:19] - [LOGGER] Hello from SeyoAWE, run e2e-42\n"
    )
    (d / "workflow_engine.log").write_text(
        "[2026-12-25 20:19:56] [INFO] [workflow_engine:129] - [WF] Workflow abc started: hello_logger\n"
        "[2026-12-25 20:19:57] [INFO] [workflow_engine:194] - [WF] Workflow abc completed SUCCESSFULLY.\n"
    )
    (d / "empty.log").write_text("")
    return d
