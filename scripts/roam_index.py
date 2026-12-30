#!/usr/bin/env python3
"""
roam-index: Local hybrid-search indexer (SQLite FTS5 + FastEmbed ONNX embeddings)
for Org-roam and Obsidian archive notes.
"""

from __future__ import annotations

import argparse
import datetime as dt
import fcntl
import hashlib
import json
import os
import re
import sqlite3
import sys
import time
import warnings
from dataclasses import dataclass
from pathlib import Path
from typing import IO, Any, Iterable, Sequence

# Suppress tqdm / HuggingFace Hub progress noise on stdout before any fastembed import
os.environ.setdefault("HF_HUB_DISABLE_PROGRESS_BARS", "1")
warnings.filterwarnings("ignore", message=".*progress bars.*")

import numpy as np

SCHEMA_VERSION = "1"
DEFAULT_MODEL = "BAAI/bge-small-en-v1.5"
DEFAULT_ROAM_DIR = "~/org/roam"
DEFAULT_ARCHIVE_DIR = "~/org/obsidian_archive"
DEFAULT_DB_PATH = "~/.local/share/roam-index/index.sqlite"
DEFAULT_CACHE_DIR = "~/.cache/roam-index"

EXCLUDED_DIRS = {"pdfs", "ltximg"}
NOTE_EXTENSIONS = {".org", ".md"}

MAX_CHUNK_CHARS = 1200
CHUNK_OVERLAP_CHARS = 150
MAX_EMBED_CHARS = 1500
MAX_CHUNKS_PER_FILE = 200
EMBED_BATCH_SIZE = 8
SNIPPET_MAX_CHARS = 240
RRF_K = 60

MOCK_DIM = 64

# Regexes for Org parsing
RE_DRAWER_START = re.compile(r"^\s*:[A-Za-z0-9_@-]+:\s*$")
RE_PROP_DRAWER_START = re.compile(r"^\s*:PROPERTIES:\s*$", re.IGNORECASE)
RE_DRAWER_END = re.compile(r"^\s*:END:\s*$", re.IGNORECASE)
RE_PROPERTY = re.compile(r"^\s*:([A-Za-z0-9_@-]+):\s*(.*?)\s*$")
RE_KEYWORD = re.compile(r"^\s*#\+([A-Za-z0-9_@-]+):\s*(.*?)\s*$")
RE_ORG_HEADING = re.compile(r"^(\*+)\s+(.*)$")
RE_MD_HEADING = re.compile(r"^(#+)\s+(.*)$")
RE_HEADING_TAGS = re.compile(r"\s+:([A-Za-z0-9_@#%:-]+):\s*$")
RE_HEADING_TODO = re.compile(
    r"^(?:TODO|DONE|NEXT|WAIT|WAITING|HOLD|CANCELLED|CANCELED|IN-PROGRESS|SOMEDAY)\s+"
)
RE_HEADING_PRIORITY = re.compile(r"^\[#[A-Za-z0-9]\]\s+")
RE_ORG_LINK = re.compile(r"\[\[(?:[^\]\[]+)\]\[([^\]\[]+)\]\]|\[\[([^\]\[]+)\]\]")
RE_DATA_URI_BASE64 = re.compile(r"data:[A-Za-z0-9_.+-]+/[A-Za-z0-9_.+-]+;base64,[A-Za-z0-9+/=\s]+")
RE_EXCALIDRAW_BLOCK = re.compile(r"^(?:#\s*)?%%\s*$|```compressed-json", re.IGNORECASE)
RE_FTS_TOKEN = re.compile(r"[A-Za-z0-9_]+")


@dataclass
class ChunkRecord:
    chunk_idx: int
    heading: str
    start_line: int
    end_line: int
    text: str


@dataclass
class ParsedNote:
    path: str
    rel_path: str
    source: str
    node_id: str
    title: str
    tags: list[str]
    people: list[str]
    mtime_ns: int
    sha256: str
    chunks: list[ChunkRecord]


class Embedder:
    """Wrapper supporting either FastEmbed ONNX model or deterministic 64-d trigram mock."""

    def __init__(self, model_name: str, cache_dir: Path, mock: bool = False) -> None:
        self.model_name = model_name
        self.cache_dir = cache_dir
        self.mock = mock
        self._model: Any = None

    def _get_model(self) -> Any:
        if self._model is None:
            self.cache_dir.mkdir(parents=True, exist_ok=True)
            from fastembed import TextEmbedding  # Lazy import

            threads = max(1, int(os.environ.get("ROAM_INDEX_THREADS", "2")))
            self._model = TextEmbedding(
                model_name=self.model_name,
                cache_dir=str(self.cache_dir),
                threads=threads,
            )
        return self._model

    @staticmethod
    def _mock_vector(text: str) -> np.ndarray:
        vec = np.zeros(MOCK_DIM, dtype=np.float32)
        norm_text = re.sub(r"\s+", " ", text.lower()).strip()
        if not norm_text:
            vec[0] = 1.0
            return vec
        padded = f"  {norm_text}  "
        for i in range(len(padded) - 2):
            trigram = padded[i : i + 3].encode("utf-8", errors="ignore")
            digest = hashlib.blake2b(trigram, digest_size=4).digest()
            h = int.from_bytes(digest, "little")
            idx = h % MOCK_DIM
            sign = 1.0 if ((h >> 8) & 1) == 0 else -1.0
            vec[idx] += sign
        norm = float(np.linalg.norm(vec))
        if norm > 0.0:
            vec /= norm
        else:
            vec[0] = 1.0
        return vec.astype(np.float32)

    def embed_documents(self, texts: Sequence[str]) -> list[np.ndarray]:
        if not texts:
            return []
        capped_texts = [t[:MAX_EMBED_CHARS] for t in texts]
        if self.mock:
            return [self._mock_vector(t) for t in capped_texts]
        model = self._get_model()
        raw_vecs = list(model.embed(capped_texts, batch_size=EMBED_BATCH_SIZE))
        out: list[np.ndarray] = []
        for v in raw_vecs:
            arr = np.asarray(v, dtype=np.float32)
            norm = float(np.linalg.norm(arr))
            if norm > 0.0:
                arr = arr / norm
            out.append(arr.astype(np.float32))
        return out

    def embed_query(self, query: str) -> np.ndarray:
        capped_query = query[:MAX_EMBED_CHARS]
        if self.mock:
            return self._mock_vector(capped_query)
        model = self._get_model()
        if hasattr(model, "query_embed"):
            raw = next(iter(model.query_embed(capped_query, batch_size=EMBED_BATCH_SIZE)))
        else:
            raw = next(iter(model.embed([capped_query], batch_size=EMBED_BATCH_SIZE)))
        arr = np.asarray(raw, dtype=np.float32)
        norm = float(np.linalg.norm(arr))
        if norm > 0.0:
            arr = arr / norm
        return arr.astype(np.float32)


def log_err(msg: str) -> None:
    print(msg, file=sys.stderr)


def acquire_sync_lock(db_path: Path, wait_seconds: float = 0.0) -> IO[str] | None:
    """
    Acquire an exclusive fcntl.flock lock on <db_dir>/sync.lock.
    Returns the open file handle if acquired, or None if already locked.
    """
    db_path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = db_path.parent / "sync.lock"
    fh = lock_path.open("a+", encoding="utf-8")
    deadline = time.monotonic() + max(0.0, wait_seconds)
    while True:
        try:
            fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            return fh
        except (BlockingIOError, OSError):
            if time.monotonic() >= deadline:
                fh.close()
                return None
            time.sleep(0.1)


def is_excluded_filename(name: str) -> bool:
    low = name.lower()
    return (
        low.endswith("_excalidraw.org")
        or low.endswith(".excalidraw.org")
        or low.endswith(".excalidraw.md")
    )


def clean_org_inline(text: str) -> str:
    """Strip base64 data URIs and replace [[link][desc]] with desc for cleaner snippets and embeddings."""
    text = RE_DATA_URI_BASE64.sub("", text)
    return RE_ORG_LINK.sub(lambda m: m.group(1) or m.group(2) or "", text)


def parse_tags_string(raw: str) -> list[str]:
    """Normalize Org/Markdown tag strings like ':tag1:tag2:' or 'tag1, tag2'."""
    if not raw:
        return []
    raw = raw.strip().strip("[]")
    parts = re.split(r"[:,\s]+", raw)
    seen: set[str] = set()
    tags: list[str] = []
    for p in parts:
        cleaned = p.strip().strip("#").lower()
        if cleaned and cleaned not in seen:
            seen.add(cleaned)
            tags.append(cleaned)
    return tags


def parse_people_string(raw: str) -> list[str]:
    """Normalize :PEOPLE: drawer property into a list of names."""
    if not raw:
        return []
    cleaned_links = clean_org_inline(raw).strip()
    if "," in cleaned_links or ";" in cleaned_links:
        parts = re.split(r"[,;]+", cleaned_links)
    elif ":" in cleaned_links and cleaned_links.startswith(":"):
        parts = [p for p in cleaned_links.split(":") if p.strip()]
    else:
        parts = [cleaned_links]
    seen: set[str] = set()
    people: list[str] = []
    for p in parts:
        name = p.strip()
        if name and name not in seen:
            seen.add(name)
            people.append(name)
    return people


def clean_heading_text(raw_heading: str) -> tuple[str, list[str]]:
    """Strip TODO state, priority cookie, and trailing :tags: from an Org heading."""
    h = raw_heading.strip()
    extra_tags: list[str] = []
    m_tags = RE_HEADING_TAGS.search(h)
    if m_tags:
        extra_tags = parse_tags_string(m_tags.group(1))
        h = h[: m_tags.start()].strip()
    h = RE_HEADING_TODO.sub("", h)
    h = RE_HEADING_PRIORITY.sub("", h)
    h = clean_org_inline(h).strip()
    return h, extra_tags


def subdivide_section(
    heading: str,
    lines_with_nums: list[tuple[int, str]],
    default_start: int,
    default_end: int,
) -> list[tuple[str, int, int, str]]:
    """
    Given non-empty body lines (line_no, text) under a section, split into chunks
    of at most ~MAX_CHUNK_CHARS with ~CHUNK_OVERLAP_CHARS overlap.
    """
    filtered = [(ln, txt) for ln, txt in lines_with_nums if txt.strip()]
    if not filtered:
        return []

    results: list[tuple[str, int, int, str]] = []
    n = len(filtered)
    idx = 0

    while idx < n:
        cur_lines: list[tuple[int, str]] = []
        cur_len = 0
        end_idx = idx

        while end_idx < n:
            ln, txt = filtered[end_idx]
            line_len = len(txt) + (1 if cur_lines else 0)
            if cur_lines and (cur_len + line_len > MAX_CHUNK_CHARS):
                break
            if not cur_lines and line_len > MAX_CHUNK_CHARS:
                # Single very long line: slice by characters with overlap
                long_text = txt
                step = max(1, MAX_CHUNK_CHARS - CHUNK_OVERLAP_CHARS)
                for offset in range(0, len(long_text), step):
                    piece = long_text[offset : offset + MAX_CHUNK_CHARS].strip()
                    if piece:
                        results.append((heading, ln, ln, piece))
                    if offset + MAX_CHUNK_CHARS >= len(long_text):
                        break
                end_idx += 1
                cur_lines = []
                break
            cur_lines.append((ln, txt))
            cur_len += line_len
            end_idx += 1

        if cur_lines:
            chunk_text = "\n".join(t for _, t in cur_lines).strip()
            start_ln = cur_lines[0][0]
            end_ln = cur_lines[-1][0]
            if chunk_text:
                results.append((heading, start_ln, end_ln, chunk_text))

        if end_idx >= n:
            break

        # Advance with ~CHUNK_OVERLAP_CHARS overlap
        overlap_chars = 0
        back_idx = end_idx
        while back_idx > idx + 1:
            prev_len = len(filtered[back_idx - 1][1]) + 1
            if overlap_chars + prev_len > CHUNK_OVERLAP_CHARS:
                break
            overlap_chars += prev_len
            back_idx -= 1
        idx = max(idx + 1, back_idx)

    return results


def parse_note_file(path: Path, rel_path: str, source: str) -> ParsedNote:
    stat = path.stat()
    raw_bytes = path.read_bytes()
    sha256 = hashlib.sha256(raw_bytes).hexdigest()
    content = raw_bytes.decode("utf-8", errors="replace")
    lines = content.splitlines()

    is_md = path.suffix.lower() == ".md"

    node_id = ""
    title = ""
    tags: list[str] = []
    people: list[str] = []

    in_drawer = False
    in_top_prop_drawer = False
    seen_first_heading = False
    in_yaml_frontmatter = False

    # Section tracking: (breadcrumb, heading_line, [(line_no, cleaned_line)])
    heading_stack: list[tuple[int, str]] = []
    sections: list[tuple[str, int, list[tuple[int, str]]]] = [("", 1, [])]

    for line_idx, raw_line in enumerate(lines):
        line_no = line_idx + 1
        stripped = raw_line.strip()

        # Optional YAML frontmatter at top of Markdown files
        if is_md and line_no == 1 and stripped == "---":
            in_yaml_frontmatter = True
            continue
        if in_yaml_frontmatter:
            if stripped in ("---", "..."):
                in_yaml_frontmatter = False
                continue
            if ":" in stripped:
                k, v = stripped.split(":", 1)
                k_low = k.strip().lower()
                v_clean = v.strip().strip("\"'")
                if k_low == "id" and not node_id:
                    node_id = v_clean
                elif k_low == "title" and not title:
                    title = v_clean
                elif k_low in ("tags", "filetags"):
                    for t in parse_tags_string(v_clean):
                        if t not in tags:
                            tags.append(t)
                elif k_low == "people":
                    for p in parse_people_string(v_clean):
                        if p not in people:
                            people.append(p)
            continue

        # Org drawer handling
        if not in_drawer and RE_PROP_DRAWER_START.match(raw_line):
            in_drawer = True
            in_top_prop_drawer = not seen_first_heading
            continue

        if not in_drawer and RE_DRAWER_START.match(raw_line):
            in_drawer = True
            in_top_prop_drawer = False
            continue

        if in_drawer:
            if RE_DRAWER_END.match(raw_line):
                in_drawer = False
                in_top_prop_drawer = False
                continue
            if in_top_prop_drawer:
                m_prop = RE_PROPERTY.match(raw_line)
                if m_prop:
                    prop_key = m_prop.group(1).upper()
                    prop_val = m_prop.group(2).strip()
                    if prop_key == "ID" and not node_id:
                        node_id = prop_val
                    elif prop_key == "PEOPLE":
                        for p in parse_people_string(prop_val):
                            if p not in people:
                                people.append(p)
                    elif prop_key in ("ROAM_TAGS", "FILETAGS", "TAGS"):
                        for t in parse_tags_string(prop_val):
                            if t not in tags:
                                tags.append(t)
            continue

        # Org #+keyword: lines
        m_kw = RE_KEYWORD.match(raw_line)
        if m_kw:
            kw = m_kw.group(1).lower()
            val = m_kw.group(2).strip()
            if kw == "title" and not title:
                title = clean_org_inline(val).strip()
            elif kw in ("filetags", "tags", "roam_tags"):
                for t in parse_tags_string(val):
                    if t not in tags:
                        tags.append(t)
            elif kw == "people":
                for p in parse_people_string(val):
                    if p not in people:
                        people.append(p)
            # Strip #+... metadata lines from body text
            continue

        # Heading detection
        if RE_EXCALIDRAW_BLOCK.search(stripped):
            break
        m_head = RE_MD_HEADING.match(raw_line) if is_md else RE_ORG_HEADING.match(raw_line)
        if m_head:
            seen_first_heading = True
            level = len(m_head.group(1))
            clean_h, h_tags = clean_heading_text(m_head.group(2))
            for t in h_tags:
                if t not in tags:
                    tags.append(t)
            while heading_stack and heading_stack[-1][0] >= level:
                heading_stack.pop()
            if clean_h:
                heading_stack.append((level, clean_h))
            breadcrumb = " > ".join(h for _, h in heading_stack)
            sections.append((breadcrumb, line_no, []))
            continue

        # Stop indexing body if an Excalidraw raw/compressed block starts
        if RE_EXCALIDRAW_BLOCK.search(stripped):
            break

        # Regular body line
        cleaned_line = clean_org_inline(raw_line)
        sections[-1][2].append((line_no, cleaned_line))

    if not title:
        title = path.stem.replace("_", " ").strip() or path.stem

    chunks: list[ChunkRecord] = []
    chunk_idx = 0
    for breadcrumb, sec_start_line, sec_lines in sections:
        if chunk_idx >= MAX_CHUNKS_PER_FILE:
            break
        sub_chunks = subdivide_section(
            breadcrumb,
            sec_lines,
            sec_start_line,
            sec_lines[-1][0] if sec_lines else sec_start_line,
        )
        if not sub_chunks and breadcrumb:
            # Heading with no body lines: keep heading searchable if no other chunks exist or as section stub
            sub_chunks = [(breadcrumb, sec_start_line, sec_start_line, breadcrumb)]
        for h_crumb, s_line, e_line, c_text in sub_chunks:
            if chunk_idx >= MAX_CHUNKS_PER_FILE:
                break
            chunks.append(
                ChunkRecord(
                    chunk_idx=chunk_idx,
                    heading=h_crumb,
                    start_line=s_line,
                    end_line=e_line,
                    text=c_text[:MAX_EMBED_CHARS],
                )
            )
            chunk_idx += 1

    if not chunks:
        total_lines = max(1, len(lines))
        chunks.append(
            ChunkRecord(
                chunk_idx=0,
                heading="",
                start_line=1,
                end_line=total_lines,
                text=title[:MAX_EMBED_CHARS],
            )
        )

    return ParsedNote(
        path=str(path.resolve()),
        rel_path=rel_path,
        source=source,
        node_id=node_id,
        title=title,
        tags=tags,
        people=people,
        mtime_ns=stat.st_mtime_ns,
        sha256=sha256,
        chunks=chunks,
    )


def format_chunk_for_embedding(title: str, tags: Sequence[str], heading: str, text: str) -> str:
    tags_str = ", ".join(tags)
    formatted = f"Title: {title}\nTags: {tags_str}\nSection: {heading}\n{text}"
    return formatted[:MAX_EMBED_CHARS]


def is_excluded_rel_parts(parts: Sequence[str]) -> bool:
    for part in parts:
        if not part:
            continue
        if part.startswith(".") or part in EXCLUDED_DIRS:
            return True
    return False


def resolve_file_against_roots(
    target_path: Path, roam_dir: Path, archive_dir: Path
) -> tuple[Path, str, str] | None:
    """
    If target_path is a valid note inside roam_dir or archive_dir (and not in excluded dirs/hidden),
    return (resolved_path, rel_path, source). Otherwise return None.
    """
    resolved = target_path.expanduser().resolve()
    if resolved.suffix.lower() not in NOTE_EXTENSIONS or is_excluded_filename(resolved.name):
        return None

    roots = [("roam", roam_dir.resolve()), ("archive", archive_dir.resolve())]
    for source, root in roots:
        try:
            rel = resolved.relative_to(root)
        except ValueError:
            continue
        if is_excluded_rel_parts(rel.parts):
            return None
        rel_posix = f"{source}/{rel.as_posix()}"
        return resolved, rel_posix, source
    return None


def iter_note_files(roam_dir: Path, archive_dir: Path) -> Iterable[tuple[Path, str, str]]:
    """Yield (resolved_path, rel_path, source) for all eligible notes under roam_dir and archive_dir."""
    roots = [("roam", roam_dir), ("archive", archive_dir)]
    for source, root in roots:
        if not root.exists() or not root.is_dir():
            continue
        root_resolved = root.resolve()
        for dirpath, dirnames, filenames in os.walk(root_resolved, followlinks=False):
            # Prune excluded and hidden directories in-place for speed
            dirnames[:] = sorted(
                d
                for d in dirnames
                if not d.startswith(".") and d not in EXCLUDED_DIRS
            )
            cur_dir = Path(dirpath)
            for fname in sorted(filenames):
                if fname.startswith(".") or is_excluded_filename(fname):
                    continue
                fpath = cur_dir / fname
                if fpath.suffix.lower() not in NOTE_EXTENSIONS:
                    continue
                rel = fpath.relative_to(root_resolved)
                if is_excluded_rel_parts(rel.parts):
                    continue
                rel_posix = f"{source}/{rel.as_posix()}"
                yield fpath, rel_posix, source


def open_db(
    db_path: Path, model_name: str, mock: bool, reset_on_mismatch: bool = True
) -> tuple[sqlite3.Connection, bool]:
    db_path.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(str(db_path), timeout=5.0)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL;")
    conn.execute("PRAGMA busy_timeout=5000;")
    conn.execute("PRAGMA synchronous=NORMAL;")

    effective_schema = f"{SCHEMA_VERSION}-mock" if mock else SCHEMA_VERSION
    wiped = ensure_schema(conn, model_name, effective_schema, reset_on_mismatch=reset_on_mismatch)
    return conn, wiped


def _create_tables(conn: sqlite3.Connection, model_name: str, effective_schema: str) -> None:
    conn.executescript(
        """
        CREATE TABLE IF NOT EXISTS meta (
            key TEXT PRIMARY KEY,
            value TEXT
        );

        CREATE TABLE IF NOT EXISTS files (
            path TEXT PRIMARY KEY,
            rel_path TEXT,
            source TEXT,
            node_id TEXT,
            title TEXT,
            tags TEXT,
            people TEXT,
            mtime_ns INTEGER,
            sha256 TEXT,
            updated_at REAL
        );

        CREATE INDEX IF NOT EXISTS idx_files_rel_path ON files(rel_path);
        CREATE INDEX IF NOT EXISTS idx_files_node_id ON files(node_id);
        CREATE INDEX IF NOT EXISTS idx_files_source ON files(source);

        CREATE TABLE IF NOT EXISTS chunks (
            id INTEGER PRIMARY KEY,
            path TEXT,
            chunk_idx INTEGER,
            heading TEXT,
            start_line INTEGER,
            end_line INTEGER,
            text TEXT,
            embedding BLOB
        );

        CREATE INDEX IF NOT EXISTS idx_chunks_path ON chunks(path);

        CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(
            title,
            tags,
            heading,
            text,
            tokenize='porter unicode61'
        );
        """
    )
    conn.execute(
        "INSERT OR REPLACE INTO meta(key, value) VALUES ('model_name', ?), ('schema_version', ?);",
        (model_name, effective_schema),
    )
    conn.commit()


def ensure_schema(
    conn: sqlite3.Connection,
    model_name: str,
    effective_schema: str,
    reset_on_mismatch: bool = True,
) -> bool:
    """
    Ensure tables exist. If model_name or schema_version changed and reset_on_mismatch is True,
    wipe tables and recreate. Returns True if an existing schema was wiped due to mismatch.
    """
    has_meta = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='meta';"
    ).fetchone()
    if not has_meta:
        _create_tables(conn, model_name, effective_schema)
        return False

    rows = dict(conn.execute("SELECT key, value FROM meta;").fetchall())
    stored_model = rows.get("model_name")
    stored_schema = rows.get("schema_version")

    if reset_on_mismatch and (stored_model != model_name or stored_schema != effective_schema):
        conn.executescript(
            """
            DROP TABLE IF EXISTS chunks_fts;
            DROP TABLE IF EXISTS chunks;
            DROP TABLE IF EXISTS files;
            DROP TABLE IF EXISTS meta;
            """
        )
        _create_tables(conn, model_name, effective_schema)
        return True

    _create_tables(conn, model_name, effective_schema)
    return False


def delete_file_records(conn: sqlite3.Connection, path_str: str) -> None:
    conn.execute(
        "DELETE FROM chunks_fts WHERE rowid IN (SELECT id FROM chunks WHERE path = ?);",
        (path_str,),
    )
    conn.execute("DELETE FROM chunks WHERE path = ?;", (path_str,))
    conn.execute("DELETE FROM files WHERE path = ?;", (path_str,))


def upsert_note(conn: sqlite3.Connection, note: ParsedNote, embeddings: Sequence[np.ndarray]) -> None:
    delete_file_records(conn, note.path)
    now = time.time()
    tags_json = json.dumps(note.tags)
    people_json = json.dumps(note.people)
    tags_fts = " ".join(note.tags)

    conn.execute(
        """
        INSERT INTO files(path, rel_path, source, node_id, title, tags, people, mtime_ns, sha256, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """,
        (
            note.path,
            note.rel_path,
            note.source,
            note.node_id,
            note.title,
            tags_json,
            people_json,
            note.mtime_ns,
            note.sha256,
            now,
        ),
    )

    for chunk, vec in zip(note.chunks, embeddings):
        cur = conn.execute(
            """
            INSERT INTO chunks(path, chunk_idx, heading, start_line, end_line, text, embedding)
            VALUES (?, ?, ?, ?, ?, ?, ?);
            """,
            (
                note.path,
                chunk.chunk_idx,
                chunk.heading,
                chunk.start_line,
                chunk.end_line,
                chunk.text,
                vec.astype(np.float32).tobytes(),
            ),
        )
        rowid = cur.lastrowid
        conn.execute(
            """
            INSERT INTO chunks_fts(rowid, title, tags, heading, text)
            VALUES (?, ?, ?, ?, ?);
            """,
            (rowid, note.title, tags_fts, chunk.heading, chunk.text),
        )


def set_last_sync(conn: sqlite3.Connection) -> str:
    ts = dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")
    conn.execute("INSERT OR REPLACE INTO meta(key, value) VALUES ('last_sync', ?);", (ts,))
    return ts


def cmd_sync(
    conn: sqlite3.Connection,
    embedder: Embedder,
    roam_dir: Path,
    archive_dir: Path,
    single_file: str | None = None,
    force: bool = False,
) -> dict[str, Any]:
    if force and not single_file:
        conn.executescript(
            """
            DELETE FROM chunks_fts;
            DELETE FROM chunks;
            DELETE FROM files;
            """
        )
        conn.commit()

    if single_file:
        target = Path(single_file).expanduser()
        resolved_str = str(target.resolve())
        resolved_info = resolve_file_against_roots(target, roam_dir, archive_dir)
        if resolved_info is None:
            # Outside both roots or under pdfs/ltximg/hidden: clean exit 0
            return {"updated": 0, "pruned": 0, "skipped": 1}

        fpath, rel_path, source = resolved_info
        if not fpath.exists():
            with conn:
                delete_file_records(conn, resolved_str)
                set_last_sync(conn)
            return {"updated": 0, "pruned": 1, "skipped": 0}

        existing = conn.execute(
            "SELECT mtime_ns, sha256 FROM files WHERE path = ?;", (str(fpath),)
        ).fetchone()
        stat = fpath.stat()
        if not force and existing and existing["mtime_ns"] == stat.st_mtime_ns:
            return {"updated": 0, "pruned": 0, "skipped": 1}

        note = parse_note_file(fpath, rel_path, source)
        if not force and existing and existing["sha256"] == note.sha256:
            with conn:
                conn.execute(
                    "UPDATE files SET mtime_ns = ?, updated_at = ? WHERE path = ?;",
                    (note.mtime_ns, time.time(), note.path),
                )
                set_last_sync(conn)
            return {"updated": 0, "pruned": 0, "skipped": 1}

        embed_inputs = [
            format_chunk_for_embedding(note.title, note.tags, c.heading, c.text)
            for c in note.chunks
        ]
        vecs = embedder.embed_documents(embed_inputs)
        with conn:
            upsert_note(conn, note, vecs)
            set_last_sync(conn)
        return {"updated": 1, "pruned": 0, "skipped": 0}

    # Full incremental sync across both roots
    existing_rows = {
        row["path"]: (row["mtime_ns"], row["sha256"], row["rel_path"])
        for row in conn.execute("SELECT path, mtime_ns, sha256, rel_path FROM files;")
    }

    seen_paths: set[str] = set()
    to_parse: list[tuple[Path, str, str, str | None]] = []
    skipped = 0

    for fpath, rel_path, source in iter_note_files(roam_dir, archive_dir):
        path_str = str(fpath)
        seen_paths.add(path_str)
        try:
            st = fpath.stat()
        except OSError:
            continue

        prev = existing_rows.get(path_str)
        if not force and prev is not None and prev[0] == st.st_mtime_ns and prev[2] == rel_path:
            skipped += 1
            continue
        to_parse.append((fpath, rel_path, source, prev[1] if prev else None))

    # Prune deleted files
    deleted_paths = set(existing_rows.keys()) - seen_paths
    if deleted_paths:
        with conn:
            for dpath in deleted_paths:
                delete_file_records(conn, dpath)

    # Parse, embed, and commit per file to keep peak RSS bounded
    mtime_only_updates: list[tuple[int, float, str, str]] = []
    updated = 0

    for fpath, rel_path, source, prev_sha in to_parse:
        try:
            note = parse_note_file(fpath, rel_path, source)
        except OSError:
            continue
        if not force and prev_sha is not None and prev_sha == note.sha256:
            mtime_only_updates.append((note.mtime_ns, time.time(), note.rel_path, note.path))
            skipped += 1
        else:
            texts = [
                format_chunk_for_embedding(note.title, note.tags, c.heading, c.text)
                for c in note.chunks
            ]
            vecs = embedder.embed_documents(texts)
            with conn:
                upsert_note(conn, note, vecs)
            updated += 1

    if mtime_only_updates:
        with conn:
            conn.executemany(
                "UPDATE files SET mtime_ns = ?, updated_at = ?, rel_path = ? WHERE path = ?;",
                mtime_only_updates,
            )

    with conn:
        set_last_sync(conn)

    return {"updated": updated, "pruned": len(deleted_paths), "skipped": skipped}


def sanitize_fts_query(query: str) -> str:
    """
    Sanitize arbitrary user query (e.g. 'MatCore-PF C++') into safe FTS5 token syntax.
    Uses OR between quoted tokens so partial lexical matches still contribute to BM25 rank.
    """
    tokens = RE_FTS_TOKEN.findall(query)
    if not tokens:
        return ""
    return " OR ".join(f'"{tok}"' for tok in tokens)


def make_snippet(text: str, max_chars: int = SNIPPET_MAX_CHARS) -> str:
    compact = re.sub(r"\s+", " ", text).strip()
    if len(compact) <= max_chars:
        return compact
    return compact[: max_chars - 1].rstrip() + "…"


def decode_json_list(raw: str | None) -> list[str]:
    if not raw:
        return []
    try:
        val = json.loads(raw)
        if isinstance(val, list):
            return [str(x) for x in val]
    except Exception:
        pass
    return [x for x in raw.split() if x]


def build_filter_clause(source: str, tag: str | None) -> tuple[str, list[Any]]:
    clauses: list[str] = []
    params: list[Any] = []
    if source in ("roam", "archive"):
        clauses.append("f.source = ?")
        params.append(source)
    if tag:
        norm_tag = tag.strip().strip(":").lower()
        if norm_tag:
            clauses.append("EXISTS (SELECT 1 FROM json_each(f.tags) WHERE lower(value) = ?)")
            params.append(norm_tag)
    if not clauses:
        return "", []
    return " AND " + " AND ".join(clauses), params


def cmd_search(
    conn: sqlite3.Connection,
    embedder: Embedder,
    query: str,
    limit: int = 8,
    source: str = "all",
    tag: str | None = None,
) -> list[dict[str, Any]]:
    filter_sql, filter_params = build_filter_clause(source, tag)

    # 1. FTS5 BM25 search
    fts_ranks: dict[int, int] = {}
    fts_query = sanitize_fts_query(query)
    if fts_query:
        sql_fts = f"""
            SELECT c.id AS chunk_id, bm25(chunks_fts) AS bm25_score
            FROM chunks_fts
            JOIN chunks c ON c.id = chunks_fts.rowid
            JOIN files f ON f.path = c.path
            WHERE chunks_fts MATCH ? {filter_sql}
            ORDER BY bm25_score ASC
            LIMIT 200;
        """
        try:
            for rank_idx, row in enumerate(
                conn.execute(sql_fts, [fts_query, *filter_params]), start=1
            ):
                fts_ranks[int(row["chunk_id"])] = rank_idx
        except sqlite3.OperationalError:
            pass

    # 2. Dense cosine similarity search
    sql_all = f"""
        SELECT
            c.id AS chunk_id,
            c.path AS path,
            c.heading AS heading,
            c.start_line AS start_line,
            c.end_line AS end_line,
            c.text AS text,
            c.embedding AS embedding,
            f.node_id AS node_id,
            f.title AS title,
            f.source AS source,
            f.rel_path AS rel_path,
            f.tags AS tags,
            f.people AS people
        FROM chunks c
        JOIN files f ON f.path = c.path
        WHERE 1=1 {filter_sql};
    """
    rows = conn.execute(sql_all, filter_params).fetchall()
    if not rows:
        return []

    q_vec = embedder.embed_query(query)
    dim = q_vec.shape[0]

    valid_rows: list[sqlite3.Row] = []
    vecs: list[np.ndarray] = []
    for r in rows:
        blob = r["embedding"]
        if not blob:
            continue
        arr = np.frombuffer(blob, dtype=np.float32)
        if arr.shape[0] == dim:
            valid_rows.append(r)
            vecs.append(arr)

    vec_ranks: dict[int, int] = {}
    vec_sims: dict[int, float] = {}
    if vecs:
        matrix = np.vstack(vecs)
        sims = matrix @ q_vec
        order = np.argsort(-sims)
        for rank_idx, idx in enumerate(order, start=1):
            cid = int(valid_rows[int(idx)]["chunk_id"])
            vec_ranks[cid] = rank_idx
            vec_sims[cid] = float(sims[int(idx)])

    row_by_id = {int(r["chunk_id"]): r for r in rows}
    candidate_ids = set(fts_ranks.keys()) | set(vec_ranks.keys())

    # 3. Reciprocal Rank Fusion + deduplicate to best chunk per note
    best_per_path: dict[str, tuple[float, float, int]] = {}
    for cid in candidate_ids:
        score = 0.0
        if cid in fts_ranks:
            score += 1.0 / (RRF_K + fts_ranks[cid])
        if cid in vec_ranks:
            score += 1.0 / (RRF_K + vec_ranks[cid])
        sim_tiebreak = vec_sims.get(cid, -1.0)
        r = row_by_id[cid]
        path_key = r["path"]
        prev = best_per_path.get(path_key)
        if prev is None or (score, sim_tiebreak) > (prev[0], prev[1]):
            best_per_path[path_key] = (score, sim_tiebreak, cid)

    ranked = sorted(best_per_path.values(), key=lambda x: (x[0], x[1]), reverse=True)[:limit]
    results: list[dict[str, Any]] = []
    for score, _sim, cid in ranked:
        r = row_by_id[cid]
        results.append(
            {
                "node_id": r["node_id"] or "",
                "title": r["title"] or "",
                "source": r["source"] or "",
                "rel_path": r["rel_path"] or "",
                "tags": decode_json_list(r["tags"]),
                "people": decode_json_list(r["people"]),
                "heading": r["heading"] or "",
                "start_line": int(r["start_line"]),
                "end_line": int(r["end_line"]),
                "score": round(float(score), 6),
                "snippet": make_snippet(r["text"] or ""),
            }
        )
    return results


def resolve_target_vectors(
    conn: sqlite3.Connection,
    embedder: Embedder,
    target: str,
    roam_dir: Path,
    archive_dir: Path,
) -> tuple[str | None, np.ndarray | None]:
    """
    Locate target note by path, rel_path, or node_id.
    Returns (excluded_path, normalized_mean_vector).
    If the target is an existing file on disk that isn't indexed yet, embeds on the fly.
    """
    target_stripped = target.strip()
    row = conn.execute(
        """
        SELECT path FROM files
        WHERE path = ? OR rel_path = ? OR node_id = ?
        LIMIT 1;
        """,
        (target_stripped, target_stripped, target_stripped),
    ).fetchone()

    if row is None:
        # Try resolving as filesystem path
        candidate_path = Path(target_stripped).expanduser()
        if candidate_path.exists():
            resolved_str = str(candidate_path.resolve())
            row = conn.execute(
                "SELECT path FROM files WHERE path = ? LIMIT 1;", (resolved_str,)
            ).fetchone()
            if row is None:
                info = resolve_file_against_roots(candidate_path, roam_dir, archive_dir)
                if info is not None:
                    fpath, rel_path, source = info
                    note = parse_note_file(fpath, rel_path, source)
                else:
                    note = parse_note_file(
                        candidate_path.resolve(), candidate_path.name, "external"
                    )
                texts = [
                    format_chunk_for_embedding(note.title, note.tags, c.heading, c.text)
                    for c in note.chunks
                ]
                vecs = embedder.embed_documents(texts)
                if not vecs:
                    return note.path, None
                mean_vec = np.mean(np.vstack(vecs), axis=0).astype(np.float32)
                norm = float(np.linalg.norm(mean_vec))
                if norm > 0.0:
                    mean_vec /= norm
                return note.path, mean_vec

    if row is None:
        return None, None

    target_path = str(row["path"])
    blobs = conn.execute(
        "SELECT embedding FROM chunks WHERE path = ? ORDER BY chunk_idx ASC;",
        (target_path,),
    ).fetchall()
    vecs = [
        np.frombuffer(b["embedding"], dtype=np.float32)
        for b in blobs
        if b["embedding"]
    ]
    if not vecs:
        return target_path, None
    mean_vec = np.mean(np.vstack(vecs), axis=0).astype(np.float32)
    norm = float(np.linalg.norm(mean_vec))
    if norm > 0.0:
        mean_vec /= norm
    return target_path, mean_vec


def cmd_similar(
    conn: sqlite3.Connection,
    embedder: Embedder,
    target: str,
    roam_dir: Path,
    archive_dir: Path,
    limit: int = 10,
    source: str = "all",
) -> list[dict[str, Any]]:
    target_path, target_vec = resolve_target_vectors(
        conn, embedder, target, roam_dir, archive_dir
    )
    if target_vec is None:
        return []

    filter_sql, filter_params = build_filter_clause(source, None)
    sql = f"""
        SELECT
            c.id AS chunk_id,
            c.path AS path,
            c.heading AS heading,
            c.start_line AS start_line,
            c.end_line AS end_line,
            c.text AS text,
            c.embedding AS embedding,
            f.node_id AS node_id,
            f.title AS title,
            f.source AS source,
            f.rel_path AS rel_path,
            f.tags AS tags,
            f.people AS people
        FROM chunks c
        JOIN files f ON f.path = c.path
        WHERE c.path != ? {filter_sql};
    """
    rows = conn.execute(sql, [target_path or "", *filter_params]).fetchall()
    if not rows:
        return []

    dim = target_vec.shape[0]
    valid_rows: list[sqlite3.Row] = []
    vecs: list[np.ndarray] = []
    for r in rows:
        blob = r["embedding"]
        if not blob:
            continue
        arr = np.frombuffer(blob, dtype=np.float32)
        if arr.shape[0] == dim:
            valid_rows.append(r)
            vecs.append(arr)

    if not vecs:
        return []

    matrix = np.vstack(vecs)
    sims = matrix @ target_vec

    best_per_path: dict[str, tuple[float, sqlite3.Row]] = {}
    for idx, sim in enumerate(sims):
        score = float(sim)
        r = valid_rows[idx]
        p = r["path"]
        prev = best_per_path.get(p)
        if prev is None or score > prev[0]:
            best_per_path[p] = (score, r)

    ranked = sorted(best_per_path.values(), key=lambda x: x[0], reverse=True)[:limit]
    results: list[dict[str, Any]] = []
    for score, r in ranked:
        results.append(
            {
                "node_id": r["node_id"] or "",
                "title": r["title"] or "",
                "source": r["source"] or "",
                "rel_path": r["rel_path"] or "",
                "tags": decode_json_list(r["tags"]),
                "people": decode_json_list(r["people"]),
                "heading": r["heading"] or "",
                "start_line": int(r["start_line"]),
                "end_line": int(r["end_line"]),
                "score": round(score, 6),
                "snippet": make_snippet(r["text"] or ""),
            }
        )
    return results


def cmd_status(conn: sqlite3.Connection, db_path: Path, default_model: str) -> dict[str, Any]:
    meta = dict(conn.execute("SELECT key, value FROM meta;").fetchall())
    roam_files = conn.execute(
        "SELECT COUNT(*) FROM files WHERE source = 'roam';"
    ).fetchone()[0]
    archive_files = conn.execute(
        "SELECT COUNT(*) FROM files WHERE source = 'archive';"
    ).fetchone()[0]
    total_chunks = conn.execute("SELECT COUNT(*) FROM chunks;").fetchone()[0]

    return {
        "db_path": str(db_path),
        "model_name": meta.get("model_name", default_model),
        "roam_files": int(roam_files),
        "archive_files": int(archive_files),
        "total_chunks": int(total_chunks),
        "last_sync": meta.get("last_sync"),
    }


def add_shared_arguments(parser: argparse.ArgumentParser, is_subparser: bool = False) -> None:
    default_val = argparse.SUPPRESS if is_subparser else None
    parser.add_argument(
        "--roam-dir",
        default=default_val,
        help=f"Path to Org-roam directory (default: {DEFAULT_ROAM_DIR})",
    )
    parser.add_argument(
        "--archive-dir",
        default=default_val,
        help=f"Path to archive directory (default: {DEFAULT_ARCHIVE_DIR})",
    )
    parser.add_argument(
        "--db",
        default=default_val,
        help=f"Path to SQLite index DB (default: {DEFAULT_DB_PATH} or $ROAM_INDEX_DB)",
    )
    parser.add_argument(
        "--model",
        default=default_val,
        help=f"Embedding model name (default: {DEFAULT_MODEL})",
    )
    parser.add_argument(
        "--cache-dir",
        default=default_val,
        help=f"FastEmbed model cache dir (default: {DEFAULT_CACHE_DIR})",
    )
    parser.add_argument(
        "--mock-embed",
        action="store_true",
        default=argparse.SUPPRESS if is_subparser else False,
        help="Use deterministic 64-dim trigram hash vectors (for offline unit tests)",
    )


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="roam-index",
        description="Local hybrid search (SQLite FTS5 + FastEmbed ONNX) for Org-roam & archive notes.",
    )
    add_shared_arguments(parser, is_subparser=False)
    subparsers = parser.add_subparsers(dest="subcommand", required=True)

    # sync
    p_sync = subparsers.add_parser("sync", help="Incrementally index notes")
    add_shared_arguments(p_sync, is_subparser=True)
    p_sync.add_argument("--file", help="Sync or prune a single file path")
    p_sync.add_argument("--force", action="store_true", help="Force full re-index")
    p_sync.add_argument("--json", action="store_true", help="Emit JSON output")

    # search
    p_search = subparsers.add_parser("search", help="Hybrid FTS5 + vector search")
    add_shared_arguments(p_search, is_subparser=True)
    p_search.add_argument("query", help="Search query string")
    p_search.add_argument("--limit", type=int, default=8, help="Max results (default: 8)")
    p_search.add_argument(
        "--source",
        choices=["all", "roam", "archive"],
        default="all",
        help="Filter by note source",
    )
    p_search.add_argument("--tag", help="Filter by tag")
    p_search.add_argument("--json", action="store_true", help="Emit JSON output")

    # similar
    p_sim = subparsers.add_parser("similar", help="Find notes semantically similar to TARGET")
    add_shared_arguments(p_sim, is_subparser=True)
    p_sim.add_argument("target", help="Target path, rel_path (roam/...), or node_id")
    p_sim.add_argument("--limit", type=int, default=10, help="Max results (default: 10)")
    p_sim.add_argument(
        "--source",
        choices=["all", "roam", "archive"],
        default="all",
        help="Filter by note source",
    )
    p_sim.add_argument("--json", action="store_true", help="Emit JSON output")

    # status
    p_status = subparsers.add_parser("status", help="Show index status and counts")
    add_shared_arguments(p_status, is_subparser=True)
    p_status.add_argument("--json", action="store_true", help="Emit JSON output")

    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    roam_dir = Path(
        getattr(args, "roam_dir", None)
        or os.environ.get("ROAM_INDEX_ROAM_DIR")
        or DEFAULT_ROAM_DIR
    ).expanduser()
    archive_dir = Path(
        getattr(args, "archive_dir", None)
        or os.environ.get("ROAM_INDEX_ARCHIVE_DIR")
        or DEFAULT_ARCHIVE_DIR
    ).expanduser()
    db_path = Path(
        getattr(args, "db", None)
        or os.environ.get("ROAM_INDEX_DB")
        or DEFAULT_DB_PATH
    ).expanduser()
    model_name = (
        getattr(args, "model", None)
        or os.environ.get("ROAM_INDEX_MODEL")
        or DEFAULT_MODEL
    )
    cache_dir = Path(
        getattr(args, "cache_dir", None)
        or os.environ.get("ROAM_INDEX_CACHE_DIR")
        or DEFAULT_CACHE_DIR
    ).expanduser()

    env_mock = os.environ.get("ROAM_INDEX_MOCK_EMBED", "").strip().lower() in (
        "1",
        "true",
        "yes",
    )
    mock_embed = bool(getattr(args, "mock_embed", False) or env_mock)

    lock_fh: IO[str] | None = None
    if args.subcommand == "sync":
        wait_secs = 5.0 if getattr(args, "file", None) else 0.0
        lock_fh = acquire_sync_lock(db_path, wait_seconds=wait_secs)
        if lock_fh is None:
            if not getattr(args, "file", None):
                log_err("roam-index sync: another sync is already running; skipping.")
            return 0

    try:
        embedder = Embedder(model_name=model_name, cache_dir=cache_dir, mock=mock_embed)
        reset_on_mismatch = args.subcommand != "status"
        conn, wiped = open_db(
            db_path,
            model_name=model_name,
            mock=mock_embed,
            reset_on_mismatch=reset_on_mismatch,
        )

        try:
            if wiped and args.subcommand != "sync":
                auto_lock = acquire_sync_lock(db_path, wait_seconds=0.0)
                if auto_lock is not None:
                    try:
                        cmd_sync(
                            conn=conn,
                            embedder=embedder,
                            roam_dir=roam_dir,
                            archive_dir=archive_dir,
                            single_file=None,
                            force=True,
                        )
                    finally:
                        auto_lock.close()

            if args.subcommand == "sync":
                stats = cmd_sync(
                    conn=conn,
                    embedder=embedder,
                    roam_dir=roam_dir,
                    archive_dir=archive_dir,
                    single_file=None if wiped else args.file,
                    force=args.force or wiped,
                )
                if args.json:
                    print(json.dumps(stats))
                else:
                    print(
                        f"sync complete: updated={stats['updated']} pruned={stats['pruned']} skipped={stats['skipped']}"
                    )
                return 0

            if args.subcommand == "search":
                results = cmd_search(
                    conn=conn,
                    embedder=embedder,
                    query=args.query,
                    limit=args.limit,
                    source=args.source,
                    tag=args.tag,
                )
                if args.json:
                    print(json.dumps(results))
                else:
                    for idx, item in enumerate(results, start=1):
                        loc = f"{item['rel_path']}:{item['start_line']}"
                        print(f"{idx}. [{item['score']:.4f}] {item['title']} ({loc})")
                        if item["heading"]:
                            print(f"   Section: {item['heading']}")
                        print(f"   {item['snippet']}")
                return 0

            if args.subcommand == "similar":
                results = cmd_similar(
                    conn=conn,
                    embedder=embedder,
                    target=args.target,
                    roam_dir=roam_dir,
                    archive_dir=archive_dir,
                    limit=args.limit,
                    source=args.source,
                )
                if args.json:
                    print(json.dumps(results))
                else:
                    for idx, item in enumerate(results, start=1):
                        loc = f"{item['rel_path']}:{item['start_line']}"
                        print(f"{idx}. [{item['score']:.4f}] {item['title']} ({loc})")
                        if item["heading"]:
                            print(f"   Section: {item['heading']}")
                        print(f"   {item['snippet']}")
                return 0

            if args.subcommand == "status":
                st = cmd_status(conn, db_path=db_path, default_model=model_name)
                if args.json:
                    print(json.dumps(st))
                else:
                    for k, v in st.items():
                        print(f"{k}: {v}")
                return 0

            return 1
        finally:
            conn.close()
    finally:
        if lock_fh is not None:
            lock_fh.close()


if __name__ == "__main__":
    sys.exit(main())
