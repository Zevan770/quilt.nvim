# quilt.nvim spec

One buffer that holds editable excerpts from many files. Search results,
references, diagnostics, and git hunks show up with real code around them. You
edit them in place, and `:w` saves every file you touched.

## Why

Neovim puts results in the quickfix list: one line per hit, no context, and
every change means a jump to another file. Zed solved this with multibuffers.
Neovim issue #30463 asks for the same thing and has no owner. Today's plugins
do part of it. quicker.nvim edits single quickfix lines. zaucy/multibuffer.nvim
shows excerpts but cannot edit through them. zdiff.nvim covers git diffs only.

The name comes from justinmk's comment on #30463: many buffers stitched
together into one "quilt".

## Requirements

- Neovim 0.11 or newer. Tested on 0.12.
- `rg` for `:Quilt grep`. `git` for `:Quilt git`.
- No other plugin. Works with any picker, completion, or LSP setup.

## Words

- **Source**: a real buffer for a file on disk.
- **Excerpt**: a run of consecutive lines from one source.
- **Quilt**: the buffer that shows all excerpts, one after another.
- **Span**: a plain-data snapshot of one excerpt's position.

All rows are 0-based and all ranges are end-exclusive, everywhere in the code.
Only the user-facing text shows 1-based line numbers.

## User-facing behaviour

### Commands

| Command | Builds a quilt from |
| --- | --- |
| `:Quilt` or `:Quilt qf` | the current quickfix list |
| `:Quilt refs` | LSP references of the symbol under the cursor |
| `:Quilt grep {pattern}` | `rg --vimgrep {pattern}` in the cwd |
| `:Quilt diagnostics [error\|warn\|info\|hint]` | diagnostics at or above that severity, all buffers |
| `:Quilt git [ref]` | `git diff -U0 [ref]` hunks; with no ref, unstaged changes |
| `:Quilt refresh` | rereads every excerpt of the current quilt from its source |

Each command opens the quilt in the current window. An empty result shows a
notice and opens nothing.

### The quilt buffer

- Name `quilt://{n}/{title}`, `buftype=acwrite`, `filetype=quilt`, `swapfile`
  off. `acwrite` lets `:w` reach our `BufWriteCmd`.
- The buffer holds only source lines. There are no header lines in the text.
- Each excerpt gets a header drawn with `virt_lines` above its first line:
  a blank line (except the first excerpt), then the path relative to the cwd,
  then `:{first line}`.
- The status column shows the source line number of each row.
- Code is highlighted with the source's treesitter highlights, projected onto
  the quilt rows. A source without a parser gets no highlight.
- Diagnostics of each source show on the matching quilt rows.

### Editing

- Any edit in the quilt changes the source right after it. The source buffer
  changes, not the file. `:w` writes every changed source with its normal
  autocmds, so format-on-save runs.
- Any change to a source, from another window, a formatter, or an LSP rename,
  shows up in the quilt.
- Undo and redo work in the quilt like any edit and flow to the sources.
  `u` after deleting a whole excerpt brings it back to its own file.
- `+`, `-`, `zd`, `:Quilt refresh`, and `:e!` in the quilt clear the quilt's
  undo history. Undoing them would otherwise delete source rows. Each source
  keeps its own history.
- Deleting every line of an excerpt deletes those lines from the source and
  hides the excerpt. Undo brings the lines and the excerpt back.
- A line inserted between two excerpts goes to the excerpt the cursor was in
  before the edit. `o` on the last line of one excerpt appends to it. `O` on
  the first line of the next prepends to that one.
- An edit that spans two excerpts, like `J` across a header, does exactly that
  to the sources: the joined line stays in the first file and leaves the
  second. `:%s` that splits lines keeps every new line in its own file.

### Keys in the quilt

Quilt keys are buffer-local and configurable. LSP features use Neovim's
standard LSP client commands and mappings, so their keymaps come from
Neovim's LSP defaults and the user's LSP configuration. Quilt sets no LSP
keymaps of its own.

| Key | Action |
| --- | --- |
| `<CR>` | open the source at this line |
| `]]` / `[[` | next / previous excerpt |
| `+` / `-` | grow / shrink context around this excerpt by `context` lines |
| `zd` | drop this excerpt from the quilt, source untouched |

`:Quilt refs` still builds a new quilt from LSP references under the cursor,
both inside a quilt and in a normal buffer.

### Config

```lua
require("quilt").setup({
  context = 3,         -- lines of context around each hit
  max_excerpts = 200,  -- refuse to build a bigger quilt, with a notice
  keys = { ... },      -- the table above; false disables a key
})
```

`setup` is optional. The commands work without it.

## Architecture

```
lua/quilt/
  model.lua    pure excerpt model, no vim.api
  sources.lua  hits from qf / grep / diagnostics / git, hits -> ranges
  lsp.lua      in-process LSP server bridging quilt positions to source clients
  decor.lua    headers, status column, highlight and diagnostic projection
  buffer.lua   the quilt buffer: two-way sync, write, edge-intent keys
  actions.lua  action keys in a quilt: open, move, expand, shrink, drop
  init.lua     setup, config, commands entry points
plugin/quilt.lua  the :Quilt command
```

Only `buffer.lua` and `init.lua` know about all the other modules.
`model.lua` knows nothing about Neovim. `lsp.lua`, `decor.lua`, and
`sources.lua` know nothing about the quilt buffer's sync. `actions.lua`
reads the model and changes what the quilt shows only through
`buffer.view`. `lsp.lua` runs one shared in-process client and tracks the
quilt buffers attached to the server; `buffer.lua` calls its `attach` and
`detach`, `init.lua` calls its `references`, and sync still flows through
the source buffers as usual.

### Shared types

```lua
---@class quilt.Range       input to model.new
---@field src integer       source bufnr
---@field start integer     first source row
---@field count integer     number of lines, >= 1

---@class quilt.Span        plain snapshot of one excerpt
---@field id integer        stable id, never reused within a model
---@field src integer
---@field src_start integer first source row
---@field q_start integer   first quilt row
---@field count integer     >= 1

---@class quilt.Hit         output of sources
---@field path string?      file path; one of path or bufnr is set
---@field bufnr integer?
---@field row integer       first row of the hit
---@field end_row integer?  exclusive; default row + 1
---@field text string?

---@class quilt.SrcEdit     a change model asks for in a source
---@field src integer
---@field first integer
---@field last integer      exclusive, old rows
---@field lines string[]

---@class quilt.QEdit       a change model asks for in the quilt
---@field first integer
---@field last integer      exclusive, old quilt rows
---@field lines string[]?   literal lines, or
---@field src integer?      read rows [src_first, src_last) from this source
---@field src_first integer?
---@field src_last integer?
```

Edit lists are applied in list order. Each edit's rows are valid after all
edits before it in the list have been applied.

### model.lua

The model is the truth about which source rows each quilt row shows. It never
reads text, except the `lines` it is given.

```lua
local M = require("quilt.model")
local m = M.new(ranges)              -- quilt.Range[] -> model
m:spans()                            -- quilt.Span[] in quilt order
m:line_count()                       -- total quilt rows
m:locate(qrow)                       -- span, src_row  | nil
m:to_quilt(src, src_row)             -- qrow | nil
m:find(id)                           -- span | nil
m:replace(id, rel_first, rel_last, lines)         -- -> quilt.SrcEdit
m:apply_source_change(src, first, last, lines)    -- -> quilt.QEdit[]
m:expand(id, above, below, src_line_count)        -- -> quilt.QEdit[]
m:shrink(id, above, below)                        -- -> quilt.QEdit[]
m:remove(id)                                      -- -> quilt.QEdit[]
m:clamp(src, src_line_count)                      -- -> quilt.QEdit[]
```

Rules:

- `new` groups ranges by source in order of first appearance, sorts each
  group by row, and merges ranges that overlap or touch. Ranges with a count
  below 1 are dropped.
- Invariants after every call:
  1. Quilt text equals the source rows of each span, concatenated in order.
  2. Every span has `count >= 0`. A span with 0 rows is collapsed: it keeps
     its place and its id so undo can bring its rows back, but it shows no
     header and `locate` never returns it. `new` never makes one.
  3. Spans of one source are contiguous in the quilt and sorted by row.
  4. Spans of one source never overlap.
- `replace(id, rel_first, rel_last, lines)` says the span's rows
  `[rel_first, rel_last)`, counted from its own first row, became `lines`. It
  returns the matching source edit, updates the span's count (which may reach
  0), and shifts later spans: their `q_start`, and the `src_start` of later
  spans of the same source. The sync layer decides which quilt rows belong to
  which span. The model only keeps the books.
- `apply_source_change(src, first, last, lines)` is called after source rows
  `[first, last)` became `lines`.
  - A change above a span shifts it. Insertion at the span's first row counts
    as above. Insertion at the row after its last row is outside.
  - A change that overlaps a span grows that span to cover the changed rows.
  - A change that overlaps several spans of the source merges them into one.
  - A span left with no rows is removed. A collapsed span inside a changed
    region is removed too. A collapsed span outside it only shifts.
  - The returned edits use `lines` when the change is literal and
    `src`/`src_first`/`src_last` when the quilt must read context rows.
- `expand` adds rows from the source, clamped to `[0, src_line_count)`, and
  merges with a neighbouring span of the same source when they meet.
  `shrink` never goes below 1 row. `remove` drops a span. These three only
  change the quilt. The sync layer must not mirror them into the source.
- `clamp` handles a source that was reloaded: spans past the new end shrink or
  go, and every remaining span is reread.

### sources.lua

```lua
local S = require("quilt.sources")
S.from_qf(list?)                -- quilt.Hit[]; default getqflist()
S.from_diagnostics(min_severity?) -- quilt.Hit[]
S.grep(pattern, opts, cb)       -- async; cb(hits | nil, err)
S.git(ref?, opts, cb)           -- async; cb(hits | nil, err)
S.parse_vimgrep(lines)          -- pure, used by grep
S.parse_diff(lines)             -- pure, used by git
S.to_ranges(hits, context)      -- loads buffers -> quilt.Range[]
S.unload(bufs)                  -- unloads them again when unmodified and not shown
```

- `to_ranges` resolves `path` to a bufnr with `bufadd` and `bufload`, marks
  buffers it created as unlisted, and pads each hit by `context` rows clamped
  to the file. It returns the bufnrs it loaded, meaning every buffer that
  was not loaded before the call, so the quilt can unload them later. A
  quickfix list makes buffers without loading them, and those count.
- Hits for files that can't be read are dropped with one notice that names
  how many were dropped.
- `parse_diff` returns one hit per hunk in the new file. A pure deletion
  hunk becomes a one-row hit at the row after the deletion, clamped.

### lsp.lua

`lsp.lua` runs one shared in-process LSP server named `quilt` in front of the
source buffers' LSP clients. Standard Neovim LSP commands and user mappings
talk to this server on quilt buffers; the server translates quilt positions
to source positions, forwards requests to the source clients, and translates
results back. The quilt sets no LSP keymaps.

```lua
---@class quilt.Pos
---@field src integer   source bufnr
---@field row integer
---@field col integer   byte column

local L = require("quilt.lsp")
L.attach(qbuf, model)        -- start or reuse the server and attach qbuf
L.detach(qbuf)               -- detach qbuf; stop the server with the last quilt
L.references(pos, cb)        -- cb(quilt.Hit[] | nil, err); used by :Quilt refs
```

- The server advertises UTF-8 position encoding and hover, definition,
  declaration, type definition, implementation, references, document
  highlight, document symbol, rename (with `prepareRename`), code action
  (with `resolve`), and an internal `workspace/executeCommand` command.
- It maps quilt positions through `model:locate` into the source buffer,
  sends each request to the source clients that support it in their own
  offset encoding, and maps responses back to the quilt.
- Locations whose source row is visible in any open quilt map to that
  quilt's URI and range, so jumps land inside the quilt. Other locations
  keep their source URI. Hover content is preserved and its range mapped.
  Document highlights and document symbols are mapped/filtered to the
  current quilt.
- References, implementation, definition, declaration, and type definition
  return standard LSP locations. Neovim's default handlers therefore use
  the standard jump or quickfix behaviour; quickfix entries for visible
  targets point at the open quilt buffers.
- `rename` forwards `prepareRename` when the source supports it. If a source
  supports rename but not `prepareRename`, the server returns the word under
  the cursor as the default range and placeholder. `rename` converts the
  workspace edit to UTF-8 and lets Neovim apply it to the source buffers;
  the quilt follows through normal source sync.
- `codeAction` aggregates actions from all source clients and passes the
  relevant source diagnostics. Edits are converted to UTF-8. Command-only
  actions and actions with a command are routed back to their originating
  source client through the internal `quilt.execute` command, and
  `codeAction/resolve` is forwarded to the originating client before the
  final action is applied.
- With no supporting source client or no result, the standard Neovim LSP
  handler shows its normal notice; no request is sent to a source that does
  not support the method.
- `L.references(pos, cb)` requests source clients directly and returns
  `quilt.Hit[]` for `:Quilt refs`. It works from a quilt or a normal buffer.
  With no supporting client it shows one notice and calls `cb(nil, err)`.

### decor.lua

```lua
local D = require("quilt.decor")
D.render(qbuf, spans)         -- headers, highlights, diagnostics; idempotent
D.lnum(qbuf, qrow)            -- string for the status column
D.statuscolumn                -- the 'statuscolumn' expression string
D.setup_highlights()          -- default links for the Quilt* groups
```

- `render` clears its own namespaces and draws again. It keeps the last
  spans per quilt so `lnum` can answer without the model.
- Highlight groups: `QuiltHeader`, `QuiltHeaderPath`, `QuiltHeaderLnum`,
  `QuiltLineNr`. Defaults link to `Title`, `Directory`, `LineNr`, `LineNr`.
- Treesitter projection reads captures from the source's parser for each
  span's rows and sets extmarks with the same `hl_group` and priority on the
  quilt rows. Captures that cross a span edge are clipped.
- Diagnostics come from `vim.diagnostic.get(src)` and are drawn as plain
  extmarks (underline, sign, end-of-line text) in a quilt namespace. They
  never go through `vim.diagnostic.set`, so the quilt adds no diagnostics of
  its own to Trouble, statuslines, or `:Quilt diagnostics`.
- `render` draws every header but projects highlights and diagnostics only
  for spans near the visible rows of each window. `render_visible(qbuf)`
  redraws that part and runs on `WinScrolled`.

### buffer.lua

The sync layer. It owns the model, the quilt buffer, and all attachments.

```lua
local B = require("quilt.buffer")
B.open(ranges, opts)   -- create and show a quilt; returns qbuf
B.get(qbuf)            -- state | nil; state.model is the quilt's model
B.resync(qbuf)         -- reread every span from its source
B.write(qbuf)          -- write changed sources
B.pending(qbuf)        -- number of queued edits not yet applied
B.flush(qbuf)          -- apply queued edits now (not from inside on_lines)
B.view(qbuf, fn)       -- flush, then apply fn(model)'s expand/shrink/remove edits
```

`opts` for `open`: `title` (string), `created` (bufnrs the quilt may unload
later), `win` (window to show it in, default current).

How sync works:

1. Each span has an extmark at its first quilt row, column 0, with
   `right_gravity = false`. Neovim moves these marks exactly through every
   edit, `:s` with `\r`, `J`, `:m`, `:sort`, and undo and redo, which restore
   them. on_lines alone can't do this: `:%s` reports one change over every
   line, so it can't tell which new line belongs to which file.
2. The quilt's `on_lines` only marks the quilt dirty and schedules a flush.
   Neovim raises E565 when another buffer is changed inside `on_lines`.
3. The flush reads the marks. A span runs from its mark to the next span's
   mark. A mark in the middle of a line, as after `J`, starts the span on the
   next line, so the joined line stays with the span above. Marks out of order,
   as after `:m`, are clamped so each start is at least the one before. The
   first span always starts at row 0.
4. For each span, the flush compares its quilt rows with its source rows,
   trims the common start and end, and applies what is left with
   `model:replace` and `nvim_buf_set_lines` on the source. Then it puts every
   mark back at its span's `q_start`.
5. A pure insertion of whole lines at a span's first row is the one case the
   marks can't decide: `o` on the last row of the span above and `O` on the
   first row of the span below give the same change. A key that recorded
   intent (10) decides it at once, in `on_lines`. Any other pure insertion
   waits until the command is over. Then the cursor row before the edit
   decides: a row above the insertion moves those marks below the new
   lines, so they join the span above. A `CursorMoved` and `CursorMovedI`
   autocmd records the cursor row. Undo and redo use neither: they replay a
   stored layout when one fits (10).
6. A quilt with no rows left, after `:%d`, still holds one empty line. When
   every mark sits at row 0 and the quilt is that one empty line, every span
   is collapsed and the line belongs to no span.
7. Each source's `on_lines` asks the model for quilt edits, reads their text
   at once, and queues them. The flush applies them before it looks at a
   dirty quilt, then puts the marks back.
8. While the flush applies an edit, the matching `on_lines` ignores it. The
   flag is per buffer and is set only around the `nvim_buf_set_lines` call.
9. A source change that arrives while the quilt is dirty, or a quilt edit
   while source edits wait in the queue, is a race. The model still follows
   every source change. The flush merges per span against the snapshot from
   the last sync: a span only the quilt changed goes to its source, a span
   only the source changed is reread, and a span both changed keeps the
   source's version with an error notice. Then the quilt is reread.
   Every source keeps a cached copy of its lines. Its changes are diffed with
   `vim.diff` against that copy, so a formatter that rewrites the whole file
   only touches the spans near rows that really changed.
10. Keys in the quilt record intent: `o`, `O`, and the puts (`p`, `P`, `]p`,
   `[p`, `gp`, `gP`) say which side a new line belongs to, even inside `:g`
   and `:normal`. Puts are only mapped when the user hasn't mapped them.
   Other pure line insertions (`:put`, `.`, `:normal! p`) use the cursor row
   before the edit, and only when the command did nothing else.
   After every sync, and before each key while the quilt has unsynced edits,
   the quilt stores which rows each span owns, keyed by its undo sequence
   number. Undo and redo always land on a state seen before, so any way back
   (`u`, `10u`, `<C-r>`, `:undo 3`) replays that layout instead of reading
   marks. View edits clear the stored layouts along with the undo history.
   A source hunk with more than 20 paired rows is applied row by row, so
   `:%s` over a whole file doesn't grow an excerpt to cover it.
11. A same-size rewrite of a range that drops several marks onto one row, as
   `:sort` does, keeps each span's rows in place.
12. `on_reload` of a source diffs the new text against the cached copy and
   feeds each hunk to `apply_source_change`, so every excerpt stays on its
   text when lines move around it. Paired rows go row by row, so an excerpt
   never grows to cover a rewrite. Then `model:clamp` rereads every span.
   Some reloads detach instead. So `on_detach` checks on the next tick: when
   the source is loaded again, it attaches again and does the same, with the
   copy read before the flush. Only when it stays unloaded are its spans
   removed.
13. `:e!` in the quilt runs `BufReadCmd`, which rereads every span and
   attaches again. `:bd` and `:bw` end the quilt.
14. When the quilt is wiped, every callback returns true to detach. Buffers
   the quilt loaded are unloaded when they are not modified and not shown.

Writing: `BufWriteCmd` on the quilt (nested, so source autocmds run) runs
`:write` in each modified source with `nvim_buf_call`, then clears the
quilt's modified flag. `:w {file}` writes nothing and says so.

## Known limits in v1

- `:m` across an excerpt edge moves the edge with the line, because Neovim
  moves extmarks with the text `:m` moves. The quilt shows where the line
  went, and `:w` writes what it shows.
- When two quilts change the same excerpt of one file in the same tick, the
  second keeps the file's version and shows an error notice.
- A put at an excerpt edge inside `:normal!` or fast typeahead, where
  mappings and CursorMoved don't run, can join the excerpt below.
- Moving across undo branches (`g-`, `g+`, `:earlier`) can put a line at an
  edge into the excerpt next to it.
- `u` in the quilt undoes the latest change it shows, including a change made
  to the file from another window, the way two windows on one buffer behave.
- A race between a quilt edit and a source edit rereads the quilt, which
  clears its undo history.

Each limit has a skipped test that names it, so a fix shows up as a test to
turn back on.

## Out of scope for v1

- Completion inside the quilt. Use `<CR>` to edit in the source.
- Semantic token projection.
- Multiple cursors across excerpts.
- Saving quilts across sessions.

## Done when

- Every test in TEST_PLAN.md passes on Neovim 0.12.
- The fuzz tests run 2000 random edits per direction with no invariant break.
- A real session works: grep a project, edit three files from one quilt,
  rename a symbol, `:w`, and the files on disk match.
