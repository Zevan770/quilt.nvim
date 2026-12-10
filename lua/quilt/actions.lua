-- The action keys of a quilt: open the source, move between excerpts, grow, shrink or drop one, and LSP at the
-- cursor. They read the quilt's model and change what it shows through quilt.buffer, never a source directly.
local decor = require("quilt.decor")
local lsp = require("quilt.lsp")

local api = vim.api
local M = {}

local function notify(msg)
  vim.notify("quilt: " .. msg, vim.log.levels.WARN)
end

-- Put the cursor on the first row of the next (dir > 0) or previous excerpt.
local function step(model, dir)
  local row = api.nvim_win_get_cursor(0)[1] - 1
  local spans = model:spans()
  local target
  if dir > 0 then
    for _, s in ipairs(spans) do
      if s.count > 0 and s.q_start > row then
        target = s.q_start
        break
      end
    end
  else
    for i = #spans, 1, -1 do
      if spans[i].count > 0 and spans[i].q_start < row then
        target = spans[i].q_start
        break
      end
    end
  end
  if target then
    vim.cmd("normal! m'")
    api.nvim_win_set_cursor(0, { target + 1, 0 })
    if target == 0 then
      decor.show_top(0)
    end
  end
end

-- An LSP location the quilt shows moves the cursor there instead of opening the file.
local function jump_in_quilt(model)
  return function(buf, row, col)
    local q = model:to_quilt(buf, row)
    if not q then
      return false
    end
    vim.cmd("normal! m'")
    api.nvim_win_set_cursor(0, { q + 1, col })
    return true
  end
end

---Map the action keys in a quilt buffer.
---@param qbuf integer
---@param model quilt.Model the quilt's model
---@param keys? table<string, string|false> action name -> lhs; false leaves it unmapped
---@param context integer rows expand and shrink add or drop on each side
function M.map(qbuf, model, keys, context)
  local buffer = require("quilt.buffer") -- not at the top: quilt.buffer requires this module
  local function with_span(fn)
    return function()
      buffer.flush(qbuf)
      local pos = api.nvim_win_get_cursor(0)
      local span, src_row = model:locate(pos[1] - 1)
      if span then
        fn(span, src_row, pos[2])
      end
    end
  end
  local function with_pos(fn)
    return with_span(function(span, src_row, col)
      fn({ src = span.src, row = src_row, col = col })
    end)
  end
  local in_quilt = { on_location = jump_in_quilt(model) }
  local actions = {
    open = with_span(function(span, src_row, col)
      vim.cmd("normal! m'")
      api.nvim_win_set_buf(0, span.src)
      vim.bo[span.src].buflisted = true
      api.nvim_win_set_cursor(0, { src_row + 1, col })
    end),
    next = function()
      step(model, 1)
    end,
    prev = function()
      step(model, -1)
    end,
    expand = with_span(function(span)
      buffer.view(qbuf, function(m)
        return m:expand(span.id, context, context, api.nvim_buf_line_count(span.src))
      end)
    end),
    shrink = with_span(function(span)
      buffer.view(qbuf, function(m)
        return m:shrink(span.id, context, context)
      end)
    end),
    drop = with_span(function(span)
      buffer.view(qbuf, function(m)
        return m:remove(span.id)
      end)
    end),
    hover = with_pos(lsp.hover),
    definition = with_pos(function(pos)
      lsp.definition(pos, in_quilt)
    end),
    implementation = with_pos(function(pos)
      lsp.implementation(pos, in_quilt)
    end),
    rename = with_pos(lsp.rename),
    code_action = with_pos(lsp.code_action),
    references = with_pos(function(pos)
      lsp.references(pos, function(hits, err)
        if not hits then
          notify(err or "no references")
          return
        end
        require("quilt").open_hits(hits, "refs")
      end)
    end),
  }
  for name, lhs in pairs(keys or {}) do
    if lhs and actions[name] then
      vim.keymap.set("n", lhs, actions[name], { buffer = qbuf, nowait = true, desc = "quilt: " .. name })
    end
  end
end

return M
