#!/bin/bash
# Note Exporter Bridge using apple-notes-parser

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXPORT_DIR="$SCRIPT_DIR/export_json"
MEDIA_DIR="$SCRIPT_DIR/export_media"
UV_DIR="$SCRIPT_DIR/uv_bin"

mkdir -p "$EXPORT_DIR"
mkdir -p "$MEDIA_DIR"
mkdir -p "$UV_DIR"

export UV_INSTALL_DIR="$UV_DIR"
export UV_CACHE_DIR="$SCRIPT_DIR/uv_cache"
export UV_TOOL_DIR="$SCRIPT_DIR/uv_tools"
export UV_PYTHON_INSTALL_DIR="$SCRIPT_DIR/uv_python"

mkdir -p "$UV_CACHE_DIR"
mkdir -p "$UV_PYTHON_INSTALL_DIR"

# --- Skip re-extraction when Apple Notes has not changed ----------------------
# apple-notes-parser re-exports the entire database and every attachment on every
# run, which is wasteful on the hourly sync. Detect "no change since last export"
# from the NoteStore SQLite modification signal (main DB + WAL, since writes land
# in the WAL before being checkpointed) and reuse the cached export in that case.
# The signal errs toward re-extracting (never toward missing a change).
NOTES_DB="$HOME/Library/Group Containers/group.com.apple.notes/NoteStore.sqlite"
STAMP_FILE="$SCRIPT_DIR/.export_stamp"

notes_change_signature() {
    local sig=""
    local f
    for f in "$NOTES_DB" "$NOTES_DB-wal"; do
        if [ -f "$f" ]; then
            sig="$sig $(stat -f '%m-%z' "$f" 2>/dev/null)"
        fi
    done
    echo "$sig"
}

CURRENT_SIG="$(notes_change_signature)"

if [ -n "$CURRENT_SIG" ] && [ -f "$STAMP_FILE" ] && [ -f "$EXPORT_DIR/notes.json" ] && [ -d "$MEDIA_DIR" ]; then
    if [ "$(cat "$STAMP_FILE" 2>/dev/null)" = "$CURRENT_SIG" ]; then
        echo "Apple Notes unchanged since last export — reusing cached export." >&2
        cat <<EOF
{
  "exportFile": "$EXPORT_DIR/notes.json",
  "mediaDir": "$MEDIA_DIR"
}
EOF
        exit 0
    fi
fi

if ! command -v uv &> /dev/null; then
    if [ ! -f "$UV_DIR/uv" ]; then
        echo "Installing uv locally..." >&2
        curl -LsSf https://astral.sh/uv/install.sh | sh >/dev/null 2>&1
    fi
    export PATH="$UV_DIR:$PATH"
fi

if [ -f "$EXPORT_DIR/notes.json" ]; then
    rm "$EXPORT_DIR/notes.json"
fi

# Create a local virtual environment so we can patch the third-party Apple Notes Parser bug
VENV_DIR="$SCRIPT_DIR/venv"
if [ ! -d "$VENV_DIR" ]; then
    echo "Creating virtual environment and installing apple-notes-parser..." >&2
    uv venv --python 3.11 "$VENV_DIR" >/dev/null 2>&1
    VIRTUAL_ENV="$VENV_DIR" uv pip install --python "$VENV_DIR" apple-notes-parser >/dev/null 2>&1

    # Patch the pathlib rglob bug related to "**" syntax
    TARGET_FILE=$(find "$VENV_DIR" -name "models.py" | grep "apple_notes_parser" | head -n 1)
    if [ -f "$TARGET_FILE" ]; then
        sed -i '' 's/media_base.rglob(filename_basename)/media_base.rglob(filename_basename.replace("**", "*"))/g' "$TARGET_FILE" 2>/dev/null || \
        sed -i 's/media_base.rglob(filename_basename)/media_base.rglob(filename_basename.replace("**", "*"))/g' "$TARGET_FILE"
    fi
fi

echo "Extracting notes to JSON..." >&2
"$VENV_DIR/bin/apple-notes-parser" export "$EXPORT_DIR/notes.json" >&2

# Clear previously-exported media before re-extracting. apple-notes-parser
# re-dumps ALL attachments on every run, so without wiping this first the folder
# accumulates run-over-run (hourly sync) and grows without bound — it reached
# ~300 GB in practice. Recreating it keeps only the current export on disk.
echo "Clearing previous media export..." >&2
rm -rf "$MEDIA_DIR"
mkdir -p "$MEDIA_DIR"

echo "Extracting media attachments..." >&2
"$VENV_DIR/bin/apple-notes-parser" attachments --save "$MEDIA_DIR" >&2

# Record the change signature so the next run can skip when nothing has changed.
echo "$CURRENT_SIG" > "$STAMP_FILE"

cat <<EOF
{
  "exportFile": "$EXPORT_DIR/notes.json",
  "mediaDir": "$MEDIA_DIR"
}
EOF
