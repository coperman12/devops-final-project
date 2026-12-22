from types import SimpleNamespace

import pytest
import yaml

import sawectl


# --- extract_module_and_method ---------------------------------------------

@pytest.mark.parametrize("action, context, expected", [
    ("slack.send", {}, ("slack", "send")),
    ("slack.default.send", {}, ("slack", "send")),
    ("context.chat.send", {"chat": {"module": "slack.default"}}, ("slack", "send")),
    ("context.missing.send", {}, (None, None)),
    ("noaction", {}, (None, None)),
])
def test_extract_module_and_method(action, context, expected):
    assert sawectl.extract_module_and_method(action, context) == expected


# --- validate_step ---------------------------------------------------------

def test_step_without_id_or_type_is_invalid(fake_modules):
    ok, msg = sawectl.validate_step({"id": "a"}, fake_modules, {})
    assert not ok
    assert "missing" in msg


def test_step_without_action_is_valid(fake_modules):
    ok, _ = sawectl.validate_step({"id": "a", "type": "action"}, fake_modules, {})
    assert ok


def test_step_with_unknown_module(fake_modules):
    step = {"id": "a", "type": "action", "action": "nope.send"}
    ok, msg = sawectl.validate_step(step, fake_modules, {})
    assert not ok
    assert "not found" in msg


def test_step_with_unknown_method(fake_modules):
    step = {"id": "a", "type": "action", "action": "demo.delete"}
    ok, msg = sawectl.validate_step(step, fake_modules, {})
    assert not ok
    assert "delete" in msg


def test_step_missing_required_input(fake_modules):
    step = {"id": "a", "type": "action", "action": "demo.send", "input": {"channel": "x"}}
    ok, msg = sawectl.validate_step(step, fake_modules, {})
    assert not ok
    assert "message" in msg


def test_step_with_required_input_passes(fake_modules):
    step = {"id": "a", "type": "action", "action": "demo.send", "input": {"message": "hi"}}
    ok, _ = sawectl.validate_step(step, fake_modules, {})
    assert ok


# --- validate_workflow_deep ------------------------------------------------

def _args(workflow, modules):
    return SimpleNamespace(workflow=str(workflow), modules=str(modules), verbose=False)


def test_sample_workflow_passes(samples_dir, engine_modules, capsys):
    sawectl.validate_workflow_deep(_args(samples_dir / "command_and_slack.yaml", engine_modules))
    assert "VALIDATION PASSED" in capsys.readouterr().out


def test_duplicate_step_ids_fail(tmp_path, samples_dir, engine_modules):
    wf = yaml.safe_load((samples_dir / "command_and_slack.yaml").read_text())
    steps = wf["workflow"]["steps"]
    steps.append(dict(steps[0]))
    bad = tmp_path / "dup.yaml"
    bad.write_text(yaml.safe_dump(wf))
    with pytest.raises(SystemExit) as exc:
        sawectl.validate_workflow_deep(_args(bad, engine_modules))
    assert exc.value.code == 1


def test_invalid_yaml_fails(tmp_path, engine_modules):
    bad = tmp_path / "bad.yaml"
    bad.write_text("workflow: [unclosed")
    with pytest.raises(SystemExit):
        sawectl.validate_workflow_deep(_args(bad, engine_modules))


def test_empty_file_fails(tmp_path, engine_modules):
    empty = tmp_path / "empty.yaml"
    empty.write_text("")
    with pytest.raises(SystemExit):
        sawectl.validate_workflow_deep(_args(empty, engine_modules))


# --- validate_all_modules --------------------------------------------------

def test_engine_modules_are_valid(engine_modules, capsys):
    sawectl.validate_all_modules(SimpleNamespace(modules=str(engine_modules)))
    assert "All module manifests passed" in capsys.readouterr().out


def test_missing_modules_dir_fails(tmp_path):
    with pytest.raises(SystemExit):
        sawectl.validate_all_modules(SimpleNamespace(modules=str(tmp_path / "none")))


def test_broken_manifest_fails(tmp_path):
    mod = tmp_path / "modules" / "broken"
    mod.mkdir(parents=True)
    (mod / "module.yaml").write_text("name: broken\n")
    with pytest.raises(SystemExit):
        sawectl.validate_all_modules(SimpleNamespace(modules=str(tmp_path / "modules")))


# --- init commands ---------------------------------------------------------

def test_init_minimal_workflow(tmp_path):
    args = SimpleNamespace(name="hello", full=False, workflows_path=str(tmp_path))
    sawectl.init_workflow(args)
    data = yaml.safe_load((tmp_path / "hello.yaml").read_text())
    assert data["workflow"]["name"] == "hello"
    assert data["workflow"]["steps"][0]["id"] == "step1"


def test_init_module_creates_files(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    sawectl.init_module(SimpleNamespace(name="mymod"))
    assert (tmp_path / "modules" / "mymod" / "module.yaml").exists()
    assert (tmp_path / "modules" / "mymod" / "mymod.py").exists()


def test_extract_enum_from_schema():
    schema = {
        "properties": {"workflow": {"$ref": "#/$defs/wf"}},
        "$defs": {"wf": {"properties": {"trigger": {"properties": {"type": {"enum": ["api", "git"]}}}}}},
    }
    assert sawectl.extract_enum_from_schema(schema, "workflow.trigger.type") == ["api", "git"]


# --- CLI entry point -------------------------------------------------------

def test_version_flag(monkeypatch, capsys):
    monkeypatch.setattr("sys.argv", ["sawectl", "--version"])
    with pytest.raises(SystemExit) as exc:
        sawectl.main()
    assert exc.value.code == 0
    assert sawectl.VERSION in capsys.readouterr().out


def test_no_command_prints_usage(monkeypatch, capsys):
    monkeypatch.setattr("sys.argv", ["sawectl"])
    with pytest.raises(SystemExit) as exc:
        sawectl.main()
    assert exc.value.code == 0
    assert "Usage: sawectl" in capsys.readouterr().out


def test_run_against_unreachable_server_fails(samples_dir, capsys):
    args = SimpleNamespace(workflow=str(samples_dir / "command_and_slack.yaml"), server="127.0.0.1:1")
    with pytest.raises(SystemExit) as exc:
        sawectl.run_workflow(args)
    assert exc.value.code == 1
    assert "Failed to trigger workflow" in capsys.readouterr().out
