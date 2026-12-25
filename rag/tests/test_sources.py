import sources


def test_key_to_path():
    assert sources.key_to_path("docs__devops.md") == "docs/devops.md"
    assert sources.key_to_path("README.md") == "README.md"


def test_markdown_is_split_by_section():
    chunks = sources.chunk_markdown("docs/x.md", "# Title\nintro\n## Part A\nalpha\n### Part B\nbeta\n")
    assert [c.ref for c in chunks] == ["Title", "Part A", "Part B"]
    assert chunks[1].text == "Part A\nalpha"
    assert all(c.kind == "doc" for c in chunks)


def test_empty_sections_are_skipped():
    chunks = sources.chunk_markdown("docs/x.md", "# Title\n## Empty\n## Full\ntext\n")
    assert [c.ref for c in chunks] == ["Full"]


def test_long_sections_are_split_under_the_limit():
    paragraphs = "\n\n".join("word " * 100 for _ in range(10))   # about 5000 characters
    chunks = sources.chunk_markdown("docs/x.md", "## Big\n" + paragraphs)
    assert len(chunks) > 1
    assert all(len(c.text) <= sources.MAX_CHARS + len("Big\n") for c in chunks)


def test_load_docs_maps_keys_and_skips_hidden_entries(docs_dir):
    chunks = sources.load_docs(str(docs_dir))
    names = {c.source for c in chunks}
    assert names == {"docs/devops.md", "engine/workflows/default/hello_logger.yaml"}


def test_load_docs_without_directory(tmp_path):
    assert sources.load_docs(str(tmp_path / "missing")) == []


def test_log_windows_have_line_ranges():
    lines = [f"line {i}\n" for i in range(1, 21)]
    chunks = sources.chunk_log("logs/a.log", lines, first_line=1)
    assert [c.ref for c in chunks] == ["lines 1-15", "lines 16-20"]
    assert chunks[0].text.splitlines()[0] == "line 1"
    assert all(c.kind == "log" for c in chunks)


def test_only_the_tail_of_a_log_is_indexed(tmp_path):
    (tmp_path / "big.log").write_text("".join(f"line {i}\n" for i in range(1, 101)))
    chunks = sources.load_logs(str(tmp_path), tail=30)
    assert chunks[0].ref == "lines 71-85"
    assert chunks[-1].ref == "lines 86-100"


def test_empty_logs_and_other_files_are_ignored(logs_dir):
    (logs_dir / "notes.txt").write_text("not a log")
    chunks = sources.load_logs(str(logs_dir))
    assert {c.source for c in chunks} == {"logs/logger.log", "logs/workflow_engine.log"}


def test_signature_changes_when_a_log_grows(logs_dir):
    before = sources.logs_signature(str(logs_dir))
    with open(logs_dir / "logger.log", "a") as f:
        f.write("another line\n")
    assert sources.logs_signature(str(logs_dir)) != before
