"""Documents and logs the assistant answers from, split into chunks.

Documents come from a ConfigMap mounted as a directory. ConfigMap keys cannot
hold "/", so a key such as docs__devops.md stands for docs/devops.md.
Logs are the engine's files in logs/, read from the engine's volume.
"""
import os
import re
from dataclasses import dataclass

MAX_CHARS = 1500       # longest chunk sent to the embedding model
LOG_WINDOW = 15        # lines per log chunk
LOG_TAIL = 600         # only the last lines of each log file are indexed

_HEADING = re.compile(r"^(#{1,3})\s+(.*)$")


@dataclass(frozen=True)
class Chunk:
    source: str   # file the text comes from, e.g. docs/devops.md, logs/logger.log
    ref: str      # where in the file: a section title or a line range
    text: str
    kind: str     # "doc" or "log"


def key_to_path(key):
    """ConfigMap key -> repository path (docs__devops.md -> docs/devops.md)."""
    return key.replace("__", "/")


def _split_long(text, limit=MAX_CHARS):
    """Split text on blank lines (then on lines) so no part is over limit."""
    if len(text) <= limit:
        return [text]
    parts, current = [], ""
    for block in re.split(r"\n\s*\n", text):
        pieces = [block] if len(block) <= limit else block.splitlines()
        for piece in pieces:
            if current and len(current) + len(piece) + 2 > limit:
                parts.append(current)
                current = ""
            current = f"{current}\n\n{piece}" if current else piece[:limit]
    if current:
        parts.append(current)
    return parts


def chunk_markdown(source, text):
    """One chunk per section (headings #, ##, ###), long sections split further."""
    chunks, title, lines = [], "top", []

    def flush():
        body = "\n".join(lines).strip()
        if body:
            for part in _split_long(body):
                chunks.append(Chunk(source, title, f"{title}\n{part}", "doc"))

    for line in text.splitlines():
        match = _HEADING.match(line)
        if match:
            flush()
            title, lines = match.group(2).strip(), []
        else:
            lines.append(line)
    flush()
    return chunks


def chunk_file(source, text):
    """Non-markdown files (YAML manifests, workflows): whole file, split if long."""
    return [Chunk(source, "file", part, "doc") for part in _split_long(text.strip()) if part]


def load_docs(docs_dir):
    chunks = []
    if not os.path.isdir(docs_dir):
        return chunks
    for name in sorted(os.listdir(docs_dir)):
        path = os.path.join(docs_dir, name)
        if name.startswith(".") or not os.path.isfile(path):
            continue   # ConfigMap mounts add hidden ..data links
        with open(path, encoding="utf-8", errors="replace") as f:
            text = f.read()
        source = key_to_path(name)
        if source.endswith(".md"):
            chunks.extend(chunk_markdown(source, text))
        else:
            chunks.extend(chunk_file(source, text))
    return chunks


def chunk_log(source, lines, first_line):
    """Windows of LOG_WINDOW lines; ref is the line range in the file."""
    chunks = []
    for start in range(0, len(lines), LOG_WINDOW):
        window = lines[start:start + LOG_WINDOW]
        text = "\n".join(line.rstrip("\n") for line in window).strip()
        if text:
            begin = first_line + start
            ref = f"lines {begin}-{begin + len(window) - 1}"
            chunks.append(Chunk(source, ref, text, "log"))
    return chunks


def load_logs(logs_dir, tail=LOG_TAIL):
    chunks = []
    if not os.path.isdir(logs_dir):
        return chunks
    for name in sorted(os.listdir(logs_dir)):
        if not name.endswith(".log"):
            continue
        with open(os.path.join(logs_dir, name), encoding="utf-8", errors="replace") as f:
            lines = f.readlines()
        kept = lines[-tail:]
        chunks.extend(chunk_log(f"logs/{name}", kept, len(lines) - len(kept) + 1))
    return chunks


def logs_signature(logs_dir):
    """Changes whenever a log file is added, grows or is rewritten."""
    if not os.path.isdir(logs_dir):
        return ()
    signature = []
    for name in sorted(os.listdir(logs_dir)):
        if name.endswith(".log"):
            stat = os.stat(os.path.join(logs_dir, name))
            signature.append((name, stat.st_size, stat.st_mtime))
    return tuple(signature)
