-- lsp.lua integration: a shared in-process LSP server in front of source clients.
local eq = MiniTest.expect.equality
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h")
local fake = dofile(root .. "/tests/helpers/fake_lsp.lua")
local L = require("quilt.lsp")
local api = vim.api

vim.cmd("runtime plugin/quilt.lua")

local dir, orig_notify, orig_notify_once, orig_input, orig_select, notices

local function write(name, lines)
  local path = dir .. "/" .. name
  vim.fn.writefile(lines, path)
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  return path, buf
end

local function uri(path)
  return (vim.uri and vim.uri.from_fname or vim.uri_from_fname)(path)
end

local function range(l1, c1, l2, c2)
  return { start = { line = l1, character = c1 }, ["end"] = { line = l2, character = c2 } }
end

local function wait(fn)
  eq(vim.wait(2000, fn, 5), true)
end

local function float_wins()
  local out = {}
  for _, win in ipairs(api.nvim_list_wins()) do
    if api.nvim_win_get_config(win).relative ~= "" then
      table.insert(out, win)
    end
  end
  return out
end

local function close_floats()
  for _, win in ipairs(float_wins()) do
    pcall(api.nvim_win_close, win, true)
  end
end

local function notice_find(pattern)
  for _, n in ipairs(notices) do
    if n:find(pattern, 1, true) then
      return true
    end
  end
  return false
end

local function wait_notice(pattern)
  wait(function()
    return notice_find(pattern)
  end)
end

local function open_quilt(hits)
  require("quilt").setup({
    context = 0,
    keys = {
      open = false,
      next = false,
      prev = false,
      expand = false,
      shrink = false,
      drop = false,
    },
  })
  local items = {}
  for _, hit in ipairs(hits) do
    table.insert(items, { filename = hit[1], lnum = hit[2], col = 1, text = "hit" })
  end
  vim.fn.setqflist({}, " ", { items = items })
  vim.cmd("Quilt qf")
  local qbuf = api.nvim_get_current_buf()
  assert(vim.startswith(api.nvim_buf_get_name(qbuf), "quilt://"), "expected a quilt buffer")
  vim.fn.setqflist({}, "r")
  return qbuf
end

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      dir = vim.fn.resolve(vim.fn.tempname())
      vim.fn.mkdir(dir, "p")
      notices = {}
      orig_notify, orig_notify_once, orig_input, orig_select = vim.notify, vim.notify_once, vim.ui.input, vim.ui.select
      vim.notify = function(msg)
        table.insert(notices, msg)
      end
      vim.notify_once = function(msg)
        table.insert(notices, msg)
      end
    end,
    post_case = function()
      vim.notify, vim.notify_once, vim.ui.input, vim.ui.select = orig_notify, orig_notify_once, orig_input, orig_select
      pcall(vim.cmd, "silent! cclose")
      pcall(vim.cmd, "silent! lclose")
      close_floats()
      fake.stop_all()
      vim.cmd("silent! %bwipeout!")
      vim.wait(200, function()
        return #vim.lsp.get_clients({ name = "quilt" }) == 0
      end, 10)
      vim.fn.delete(dir, "rf")
    end,
  },
})

local function encoding_test(enc, expected_char)
  local path, buf = write("a.txt", { "é😀x" })
  local s = fake.start(buf, {
    encoding = enc,
    handlers = { ["textDocument/hover"] = { contents = "x" } },
  })
  local qbuf = open_quilt({ { path, 1 } })
  api.nvim_win_set_cursor(0, { 1, 6 })
  vim.lsp.buf.hover()
  wait(function()
    return #s:calls("textDocument/hover") == 1
  end)
  local p = s:calls("textDocument/hover")[1].params
  eq(p.position, { line = 0, character = expected_char })
  eq(p.textDocument.uri, uri(path))
  wait(function()
    return #float_wins() > 0
  end)
  close_floats()
  eq(qbuf ~= buf, true)
end

T["position goes out in utf-16 for a line with multibyte text"] = function()
  encoding_test("utf-16", 3)
end

T["position goes out in utf-8 for a line with multibyte text"] = function()
  encoding_test("utf-8", 6)
end

T["hover opens a float with the markdown content"] = function()
  local path, buf = write("a.txt", { "hello" })
  fake.start(buf, {
    handlers = { ["textDocument/hover"] = { contents = { kind = "markdown", value = "**bold** text" } } },
  })
  open_quilt({ { path, 1 } })
  api.nvim_win_set_cursor(0, { 1, 1 })
  vim.lsp.buf.hover()
  wait(function()
    return #float_wins() > 0
  end)
  local lines = api.nvim_buf_get_lines(api.nvim_win_get_buf(float_wins()[1]), 0, -1, false)
  eq(table.concat(lines, "\n"):find("bold", 1, true) ~= nil, true)
  close_floats()
end

T["definition jumps inside the quilt for a visible target"] = function()
  local a_path, a_buf = write("a.txt", { "call()" })
  local b_path = write("b.txt", { "zero", "one", "é😀def" })
  local s = fake.start(a_buf, {
    handlers = {
      ["textDocument/definition"] = { { uri = uri(b_path), range = range(2, 3, 2, 6) } },
    },
  })
  local qbuf = open_quilt({ { a_path, 1 }, { b_path, 3 } })
  api.nvim_win_set_cursor(0, { 1, 0 })
  vim.lsp.buf.definition()
  wait(function()
    local pos = api.nvim_win_get_cursor(0)
    return api.nvim_get_current_buf() == qbuf and pos[1] == 2 and pos[2] == 6
  end)
  eq(s:calls("textDocument/definition")[1].params.textDocument.uri, uri(a_path))
  eq(s:calls("textDocument/definition")[1].params.position, { line = 0, character = 0 })
end

T["definition opens the source file for a target outside the quilt"] = function()
  local a_path, a_buf = write("a.txt", { "call()" })
  local b_path, b_buf = write("b.txt", { "zero", "one", "two", "three", "four", "five" })
  fake.start(a_buf, {
    handlers = {
      ["textDocument/definition"] = { { uri = uri(b_path), range = range(4, 0, 4, 4) } },
    },
  })
  local qbuf = open_quilt({ { a_path, 1 } })
  api.nvim_win_set_cursor(0, { 1, 0 })
  vim.lsp.buf.definition()
  wait(function()
    return api.nvim_get_current_buf() == b_buf
  end)
  eq(api.nvim_win_get_cursor(0)[1], 5)
  eq(qbuf ~= b_buf, true)
end

T["declaration and typeDefinition map to quilt coordinates"] = function()
  local a_path, a_buf = write("a.txt", { "alpha", "beta" })
  local s = fake.start(a_buf, {
    handlers = {
      ["textDocument/declaration"] = { { uri = uri(a_path), range = range(1, 0, 1, 4) } },
      ["textDocument/typeDefinition"] = { { uri = uri(a_path), range = range(0, 0, 0, 5) } },
    },
  })
  local qbuf = open_quilt({ { a_path, 1 }, { a_path, 2 } })
  api.nvim_win_set_cursor(0, { 1, 0 })
  vim.lsp.buf.declaration()
  wait(function()
    return api.nvim_win_get_cursor(0)[1] == 2 and api.nvim_win_get_cursor(0)[2] == 0
  end)
  api.nvim_win_set_cursor(0, { 1, 0 })
  vim.lsp.buf.type_definition()
  wait(function()
    local pos = api.nvim_win_get_cursor(0)
    return api.nvim_get_current_buf() == qbuf and pos[1] == 1 and pos[2] == 0
  end)
  eq(#s:calls("textDocument/declaration"), 1)
  eq(#s:calls("textDocument/typeDefinition"), 1)
end

T["implementation and references use the standard quickfix list with quilt URIs"] = function()
  local a_path, a_buf = write("a.txt", { "fn xy()", "xy()", "xy()" })
  local s = fake.start(a_buf, {
    handlers = {
      ["textDocument/implementation"] = { { uri = uri(a_path), range = range(0, 3, 0, 5) } },
      ["textDocument/references"] = {
        { uri = uri(a_path), range = range(0, 3, 0, 5) },
        { uri = uri(a_path), range = range(2, 0, 2, 2) },
      },
    },
  })
  local qbuf = open_quilt({ { a_path, 1 } })
  api.nvim_win_set_cursor(0, { 1, 3 })
  vim.lsp.buf.implementation()
  wait(function()
    return #vim.fn.getqflist() > 0
  end)
  local impl = vim.fn.getqflist()
  eq(#impl, 1)
  eq(impl[1].bufnr, qbuf)
  eq(impl[1].lnum, 1)
  eq(impl[1].col, 4)
  pcall(vim.cmd, "cclose")
  api.nvim_win_set_cursor(0, { 1, 3 })
  vim.lsp.buf.references()
  wait(function()
    return #vim.fn.getqflist() == 2
  end)
  local refs = vim.fn.getqflist()
  local by_file = {}
  for _, item in ipairs(refs) do
    local filename = item.bufnr ~= 0 and api.nvim_buf_get_name(item.bufnr) or a_path
    table.insert(by_file, { filename = filename, lnum = item.lnum, col = item.col })
  end
  table.sort(by_file, function(x, y)
    return x.lnum < y.lnum
  end)
  eq(by_file[1], { filename = api.nvim_buf_get_name(qbuf), lnum = 1, col = 4 })
  eq(by_file[2], { filename = a_path, lnum = 3, col = 1 })
  eq(s:calls("textDocument/references")[1].params.context.includeDeclaration, true)
  pcall(vim.cmd, "cclose")
end

T["documentHighlight maps ranges back to the quilt"] = function()
  local a_path, a_buf = write("a.txt", { "é😀 foo", "bar" })
  local s = fake.start(a_buf, {
    encoding = "utf-16",
    handlers = {
      ["textDocument/documentHighlight"] = {
        { range = range(0, 4, 0, 7), kind = 1 },
        { range = range(1, 0, 1, 3), kind = 2 },
      },
    },
  })
  local qbuf = open_quilt({ { a_path, 1 } })
  api.nvim_win_set_cursor(0, { 1, 7 })
  local captured
  local orig = vim.lsp.handlers["textDocument/documentHighlight"]
  vim.lsp.handlers["textDocument/documentHighlight"] = function(err, result, ctx, config)
    captured = { err = err, result = result, ctx = ctx }
    return orig(err, result, ctx, config)
  end
  vim.lsp.buf.document_highlight()
  wait(function()
    return captured ~= nil
  end)
  vim.lsp.handlers["textDocument/documentHighlight"] = orig
  eq(captured.err, nil)
  -- The source range covers the visible "foo" only; the hidden second row is dropped.
  eq(captured.result, { { range = range(0, 7, 0, 10), kind = 1 } })
  eq(captured.ctx.bufnr, qbuf)
  eq(s:calls("textDocument/documentHighlight")[1].params.position, { line = 0, character = 4 })
end

T["documentSymbol maps DocumentSymbol and SymbolInformation to the quilt"] = function()
  local a_path, a_buf = write("a.txt", { "local fn = function()", "  return 1", "end", "local other = 2" })
  local s = fake.start(a_buf, {
    encoding = "utf-16",
    handlers = {
      ["textDocument/documentSymbol"] = {
        {
          name = "fn",
          kind = 12,
          range = range(0, 0, 2, 3),
          selectionRange = range(0, 6, 0, 8),
          children = {
            {
              name = "return",
              kind = 13,
              range = range(1, 2, 1, 10),
              selectionRange = range(1, 2, 1, 8),
            },
          },
        },
        {
          name = "other",
          kind = 13,
          range = range(3, 0, 3, 15),
          selectionRange = range(3, 6, 3, 11),
        },
      },
    },
  })
  local qbuf = open_quilt({ { a_path, 1 }, { a_path, 2 } })
  vim.lsp.buf.document_symbol({ loclist = false })
  wait(function()
    return #vim.fn.getqflist() > 0
  end)
  local items = vim.fn.getqflist()
  eq(#items, 2)
  eq(items[1].bufnr, qbuf)
  eq(items[1].lnum, 1)
  eq(items[1].col, 7)
  eq(items[1].text:find("fn", 1, true) ~= nil, true)
  eq(items[2].bufnr, qbuf)
  eq(items[2].lnum, 2)
  eq(items[2].col, 3)
  eq(items[2].text:find("return", 1, true) ~= nil, true)
  eq(s:calls("textDocument/documentSymbol")[1].params.textDocument.uri, uri(a_path))
  pcall(vim.cmd, "cclose")
  -- SymbolInformation form uses a location on a visible source line.
  s.handlers["textDocument/documentSymbol"] = {
    { name = "info", kind = 12, location = { uri = uri(a_path), range = range(1, 2, 1, 8) } },
  }
  vim.lsp.buf.document_symbol({ loclist = false })
  wait(function()
    local qf = vim.fn.getqflist()
    return #qf == 1 and qf[1].text:find("info", 1, true) ~= nil
  end)
  local info = vim.fn.getqflist()[1]
  eq(info.bufnr, qbuf)
  eq(info.lnum, 2)
  eq(info.col, 3)
  pcall(vim.cmd, "cclose")
end

T["rename converts the source range from utf-16 and applies to the source"] = function()
  local a_path, a_buf = write("a.txt", { "é😀 foo" })
  local s = fake.start(a_buf, {
    encoding = "utf-16",
    handlers = {
      ["textDocument/rename"] = function(params)
        return {
          changes = {
            [uri(a_path)] = { { range = range(0, 4, 0, 7), newText = params.newName } },
          },
        }
      end,
    },
  })
  local qbuf = open_quilt({ { a_path, 1 } })
  api.nvim_win_set_cursor(0, { 1, 7 })
  local input_opts
  vim.ui.input = function(opts, on_confirm)
    input_opts = opts
    on_confirm("bar")
  end
  vim.lsp.buf.rename()
  wait(function()
    return api.nvim_buf_get_lines(a_buf, 0, -1, false)[1] == "é😀 bar"
  end)
  eq(input_opts.default, "foo")
  eq(s:calls("textDocument/rename")[1].params.position, { line = 0, character = 4 })
  eq(s:calls("textDocument/rename")[1].params.newName, "bar")
  eq(api.nvim_buf_get_lines(qbuf, 0, -1, false)[1], "é😀 bar")
end

T["rename forwards prepareRename when the source supports it"] = function()
  local a_path, a_buf = write("a.txt", { "foo = foo" })
  local s = fake.start(a_buf, {
    capabilities = { renameProvider = { prepareProvider = true } },
    handlers = {
      ["textDocument/prepareRename"] = function()
        return { range = range(0, 0, 0, 3), placeholder = "foo" }
      end,
      ["textDocument/rename"] = function(params)
        return { changes = { [uri(a_path)] = { { range = range(0, 0, 0, 3), newText = params.newName } } } }
      end,
    },
  })
  open_quilt({ { a_path, 1 } })
  api.nvim_win_set_cursor(0, { 1, 1 })
  vim.ui.input = function(_, on_confirm)
    on_confirm("baz")
  end
  vim.lsp.buf.rename()
  wait(function()
    return api.nvim_buf_get_lines(a_buf, 0, -1, false)[1] == "baz = foo"
  end)
  eq(#s:calls("textDocument/prepareRename"), 1)
  eq(s:calls("textDocument/prepareRename")[1].params.position, { line = 0, character = 1 })
end

T["codeAction converts edit ranges and applies the chosen action"] = function()
  local a_path, a_buf = write("a.txt", { "é😀 foo = 1" })
  local titles
  vim.ui.select = function(items, opts, on_choice)
    titles = vim.tbl_map(opts.format_item, items)
    on_choice(items[1])
  end
  local s = fake.start(a_buf, {
    encoding = "utf-16",
    handlers = {
      ["textDocument/codeAction"] = {
        {
          title = "Fix",
          edit = {
            changes = {
              [uri(a_path)] = { { range = range(0, 4, 0, 7), newText = "bar" } },
            },
          },
        },
      },
    },
  })
  open_quilt({ { a_path, 1 } })
  api.nvim_win_set_cursor(0, { 1, 7 })
  vim.lsp.buf.code_action()
  wait(function()
    return api.nvim_buf_get_lines(a_buf, 0, -1, false)[1] == "é😀 bar = 1"
  end)
  eq(titles, { "Fix" })
  eq(s:calls("textDocument/codeAction")[1].params.textDocument.uri, uri(a_path))
  eq(s:calls("textDocument/codeAction")[1].params.context.triggerKind ~= nil, true)
end

T["codeAction routes source commands back to the source client"] = function()
  local a_path, a_buf = write("a.txt", { "abc" })
  vim.ui.select = function(items, _, on_choice)
    on_choice(items[1])
  end
  local s = fake.start(a_buf, {
    handlers = {
      ["textDocument/codeAction"] = {
        { title = "Run", command = "fake.command", arguments = { "arg" } },
      },
      ["workspace/executeCommand"] = function()
        return true
      end,
    },
  })
  open_quilt({ { a_path, 1 } })
  api.nvim_win_set_cursor(0, { 1, 1 })
  vim.lsp.buf.code_action()
  wait(function()
    return #s:calls("workspace/executeCommand") == 1
  end)
  eq(s:calls("workspace/executeCommand")[1].params, { command = "fake.command", arguments = { "arg" } })
end

T["codeAction resolve is forwarded to the source client"] = function()
  local a_path, a_buf = write("a.txt", { "abc" })
  local selected = false
  vim.ui.select = function(items, _, on_choice)
    selected = true
    on_choice(items[1])
  end
  local s = fake.start(a_buf, {
    handlers = {
      ["textDocument/codeAction"] = { { title = "Resolve", data = { token = 42 } } },
      ["codeAction/resolve"] = function(action)
        return {
          title = action.title,
          data = action.data,
          edit = { changes = { [uri(a_path)] = { { range = range(0, 0, 0, 1), newText = "X" } } } },
        }
      end,
    },
  })
  open_quilt({ { a_path, 1 } })
  api.nvim_win_set_cursor(0, { 1, 1 })
  vim.lsp.buf.code_action()
  wait(function()
    return api.nvim_buf_get_lines(a_buf, 0, -1, false)[1] == "Xbc"
  end)
  eq(selected, true)
  eq(#s:calls("codeAction/resolve"), 1)
  eq(s:calls("codeAction/resolve")[1].params.data, { token = 42 })
end

T["no source client gives standard Neovim notices for every method"] = function()
  local a_path, a_buf = write("a.txt", { "local foo = 1" })
  open_quilt({ { a_path, 1 } })
  api.nvim_win_set_cursor(0, { 1, 6 })

  vim.lsp.buf.hover()
  wait_notice("No information available")

  vim.lsp.buf.definition()
  wait_notice("No definition found")

  vim.lsp.buf.declaration()
  wait_notice("No declaration found")

  vim.lsp.buf.type_definition()
  wait_notice("No type definition found")

  vim.lsp.buf.implementation()
  wait_notice("No implementation found")

  vim.lsp.buf.document_symbol({ loclist = false })
  wait_notice("No document symbols found")

  vim.lsp.buf.code_action()
  wait_notice("No code actions available")

  vim.lsp.buf.rename()
  wait_notice("Nothing to rename")

  local called, ref_err
  L.references({ src = a_buf, row = 0, col = 6 }, function(hits, err)
    called = true
    eq(hits, nil)
    ref_err = err
  end)
  eq(called, true)
  eq(type(ref_err), "string")
  wait_notice("no LSP client supports textDocument/references")
end

T["Quilt refs works from a non-quilt source buffer"] = function()
  local a_path, a_buf = write("a.txt", { "x = 1", "y = x" })
  local s = fake.start(a_buf, {
    handlers = {
      ["textDocument/references"] = {
        { uri = uri(a_path), range = range(0, 0, 0, 1) },
        { uri = uri(a_path), range = range(1, 4, 1, 5) },
      },
    },
  })
  api.nvim_win_set_buf(0, a_buf)
  api.nvim_win_set_cursor(0, { 1, 0 })
  vim.cmd("Quilt refs")
  wait(function()
    local name = api.nvim_buf_get_name(api.nvim_get_current_buf())
    return vim.startswith(name, "quilt://")
  end)
  local lines = api.nvim_buf_get_lines(api.nvim_get_current_buf(), 0, -1, false)
  eq(lines, { "x = 1", "y = x" })
  eq(s:calls("textDocument/references")[1].params.context.includeDeclaration, true)
end

T["the in-process client is shared across quilts and detached with the last one"] = function()
  local a_path = write("a.txt", { "a" })
  local b_path = write("b.txt", { "b" })
  local qbuf1 = open_quilt({ { a_path, 1 } })
  wait(function()
    local clients = vim.lsp.get_clients({ name = "quilt" })
    return #clients == 1 and not clients[1]:is_stopped()
  end)
  local client = vim.lsp.get_clients({ name = "quilt" })[1]
  local id = client.id
  local qbuf2 = open_quilt({ { b_path, 1 } })
  wait(function()
    local clients = vim.lsp.get_clients({ name = "quilt" })
    return #clients == 1 and clients[1].id == id and clients[1].attached_buffers[qbuf2] ~= nil
  end)
  local all = vim.lsp.get_clients({ name = "quilt" })
  eq(#all, 1)
  eq(all[1].id, id)
  eq(all[1].attached_buffers[qbuf1] ~= nil, true)
  eq(all[1].attached_buffers[qbuf2] ~= nil, true)

  api.nvim_buf_delete(qbuf1, { force = true })
  wait(function()
    local c = vim.lsp.get_client_by_id(id)
    return c ~= nil and c.attached_buffers[qbuf1] == nil
  end)
  eq(vim.lsp.get_client_by_id(id).attached_buffers[qbuf1], nil)
  eq(vim.lsp.get_client_by_id(id).attached_buffers[qbuf2] ~= nil, true)

  api.nvim_buf_delete(qbuf2, { force = true })
  wait(function()
    return #vim.lsp.get_clients({ name = "quilt" }) == 0
  end)
end

T["reloading with :e! keeps the quilt client attached"] = function()
  local a_path, a_buf = write("a.txt", { "hello" })
  local s = fake.start(a_buf, { handlers = { ["textDocument/hover"] = { contents = "x" } } })
  local qbuf = open_quilt({ { a_path, 1 } })
  local client = vim.lsp.get_clients({ name = "quilt" })[1]
  eq(client.attached_buffers[qbuf] ~= nil, true)
  vim.cmd("edit!")
  wait(function()
    return vim.lsp.get_clients({ name = "quilt" })[1] ~= nil
  end)
  local again = vim.lsp.get_clients({ name = "quilt" })[1]
  eq(again.attached_buffers[qbuf] ~= nil, true)
  api.nvim_win_set_cursor(0, { 1, 1 })
  vim.lsp.buf.hover()
  wait(function()
    return #s:calls("textDocument/hover") == 1
  end)
  close_floats()
end

T["requests do not recurse when a model points at its own quilt buffer"] = function()
  local buf = api.nvim_create_buf(true, false)
  api.nvim_buf_set_name(buf, "quilt://test/self")
  api.nvim_buf_set_lines(buf, 0, -1, false, { "x = 1" })
  local model = require("quilt.model").new({ { src = buf, start = 0, count = 1 } })
  L.attach(buf, model)
  api.nvim_set_current_buf(buf)
  api.nvim_win_set_cursor(0, { 1, 0 })
  vim.lsp.buf.definition()
  wait_notice("No definition found")
  L.detach(buf)
  api.nvim_buf_delete(buf, { force = true })
end

return T
