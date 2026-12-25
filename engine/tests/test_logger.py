import inspect
import logging

import pytest
import yaml

from logger.logger import LEVELS, Logger


@pytest.fixture
def module():
    return Logger(context={"run_id": "42"}, prefix="test")


def test_keeps_context_and_config(module):
    assert module.context == {"run_id": "42"}
    assert module.config == {"prefix": "test"}


def test_run_logs_the_message_at_info_by_default(module, caplog):
    with caplog.at_level(logging.DEBUG, logger="logger"):
        result = module.run("Hello")

    assert result == {"status": "ok", "message": "Message logged",
                      "data": {"message": "Hello", "level": "info"}}
    assert [(r.levelname, r.getMessage()) for r in caplog.records] == [("INFO", "[LOGGER] Hello")]


@pytest.mark.parametrize("level", sorted(LEVELS))
def test_run_uses_the_requested_level(module, caplog, level):
    with caplog.at_level(logging.DEBUG, logger="logger"):
        result = module.run("msg", level=level)

    assert result["status"] == "ok"
    assert caplog.records[-1].levelname == level.upper()


def test_level_is_case_insensitive(module, caplog):
    with caplog.at_level(logging.DEBUG, logger="logger"):
        result = module.run("msg", level="WARNING")

    assert result["data"]["level"] == "warning"
    assert caplog.records[-1].levelname == "WARNING"


def test_unknown_level_fails_without_logging(module, caplog):
    with caplog.at_level(logging.DEBUG, logger="logger"):
        result = module.run("msg", level="loud")

    assert result["status"] == "fail"
    assert "loud" in result["message"]
    assert caplog.records == []


def test_manifest_matches_the_code(modules_dir):
    manifest = yaml.safe_load((modules_dir / "logger" / "module.yaml").read_text())
    assert manifest["class"] == Logger.__name__

    for method in manifest["methods"]:
        params = inspect.signature(getattr(Logger, method["name"])).parameters
        for arg in method["arguments"]:
            assert arg["name"] in params
            has_default = params[arg["name"]].default is not inspect.Parameter.empty
            assert has_default != arg.get("required", False)


def test_workflows_call_an_existing_method(workflows_dir):
    for path in sorted(workflows_dir.glob("*.yaml")):
        steps = yaml.safe_load(path.read_text())["workflow"]["steps"]
        for step in steps:
            package, cls, method = step["action"].split(".")
            if package == "logger":
                assert cls == Logger.__name__, path.name
                assert callable(getattr(Logger, method)), path.name
