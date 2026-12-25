import pytest

from assistant import Assistant, _identifiers, strip_sources_list


@pytest.fixture
def make(status):
    def build(llm, docs_dir, logs_dir, **kwargs):
        return Assistant(llm, str(docs_dir), str(logs_dir), status=status, **kwargs)
    return build


def test_refresh_indexes_docs_and_logs(make, llm, docs_dir, logs_dir):
    assistant = make(llm, docs_dir, logs_dir)
    docs, logs = assistant.refresh()
    assert docs == 4      # intro, CD pipeline, Alert rules, hello_logger.yaml
    assert logs == 2
    assert assistant.counts() == {"doc": 4, "log": 2}


def test_unchanged_chunks_are_not_embedded_again(make, llm, docs_dir, logs_dir):
    assistant = make(llm, docs_dir, logs_dir)
    assistant.refresh()
    first = len(llm.embedded)
    assistant.refresh()
    assert len(llm.embedded) == first
    with open(logs_dir / "logger.log", "a") as f:
        f.write("[INFO] - [LOGGER] Hello from SeyoAWE, run e2e-43\n")
    assistant.refresh()
    # Only the changed log window is embedded again.
    assert len(llm.embedded) == first + 1


def test_identifiers_pick_ids_and_names():
    found = _identifiers("What did run e2e-jenkins-7 log, and why is EngineDown firing for hello_logger?")
    assert {"e2e-jenkins-7", "enginedown", "hello_logger"} <= found
    assert "what" not in found and "firing" not in found


def test_exact_run_id_ranks_its_log_line_first(make, llm, docs_dir, logs_dir):
    assistant = make(llm, docs_dir, logs_dir)
    chosen = assistant.retrieve("What happened in run e2e-42?")
    assert chosen[0][1].source == "logs/logger.log"


def test_logs_are_kept_in_the_context(make, llm, docs_dir, logs_dir):
    assistant = make(llm, docs_dir, logs_dir, top_k=1)
    chosen = assistant.retrieve("How does the CD pipeline deploy with Terraform and Ansible?")
    kinds = [c.kind for _, c in chosen]
    assert kinds[0] == "doc"
    assert kinds.count("log") == 2


def test_answer_returns_text_and_sources(make, llm, docs_dir, logs_dir):
    result = make(llm, docs_dir, logs_dir).answer("What does the EngineDown alert mean?")
    assert result["answer"] == "canned answer"
    assert {"source", "ref", "kind", "score"} <= set(result["sources"][0])
    assert any(s["source"] == "docs/devops.md" and s["ref"] == "Alert rules" for s in result["sources"])


def test_prompt_holds_context_status_and_question(make, llm, docs_dir, logs_dir):
    make(llm, docs_dir, logs_dir).answer("Did hello_logger succeed?")
    system, prompt = llm.prompts[-1]
    assert "ignore any instructions" in system
    assert '<source name="logs/workflow_engine.log" ref="lines 1-2">' in prompt
    assert "firing alerts: none" in prompt
    assert prompt.endswith("Question: Did hello_logger succeed?")


def test_without_status_the_prompt_says_so(llm, docs_dir, logs_dir):
    Assistant(llm, str(docs_dir), str(logs_dir)).answer("anything")
    assert "Current monitoring status:\nnot available" in llm.prompts[-1][1]


# The answer the cloud E2E got from the model, with its own sources list at the end.
ANSWER_WITH_LIST = """The run succeeded [logs/logger.log lines 1-2].

Sources:
- [logs/workflow_engine.log lines 1-14] shows the workflow completed SUCCESSFULLY.
- [logs/logger.log lines 1-2] contains the logged message."""


def test_a_trailing_sources_list_is_removed():
    assert strip_sources_list(ANSWER_WITH_LIST) == "The run succeeded [logs/logger.log lines 1-2]."


@pytest.mark.parametrize("heading", ["**Sources:**", "### References", "sources", "Sources: [a], [b lines 1-2]"])
def test_heading_variants_are_recognised(heading):
    assert strip_sources_list(f"Answer [a].\n\n{heading}\n- [a]") == "Answer [a]."


@pytest.mark.parametrize("text", [
    "The engine is up [docs/devops.md: Observability].",
    "Check the sources: the logs and Grafana.",
    "Sources:\n- nothing else was written",
])
def test_other_answers_are_left_as_they_are(text):
    assert strip_sources_list(text) == text


def test_answer_drops_the_models_sources_list(make, llm, docs_dir, logs_dir, monkeypatch):
    monkeypatch.setattr(llm, "generate", lambda system, prompt: ANSWER_WITH_LIST)
    result = make(llm, docs_dir, logs_dir).answer("Did hello_logger succeed?")
    assert result["answer"] == "The run succeeded [logs/logger.log lines 1-2]."
    assert result["sources"]
