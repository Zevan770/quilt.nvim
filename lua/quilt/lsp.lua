-- In-process LSP bridge for quilt buffers. The server maps quilt positions to
-- source positions and translates source responses back into quilt coordinates.
local M = {}

local api = vim.api
local uri_api = vim.uri

---@class quilt.LSPBridge
---@field qbuf integer
---@field model quilt.Model
---@field src integer
---@field src_row integer
---@field span quilt.Span

local models = {} -- qbuf -> quilt.Model
local client_id
local server_handlers = {}

local capabilities = {
  positionEncoding = "utf-8",
  hoverProvider = true,
  definitionProvider = true,
  declarationProvider = true,
  typeDefinitionProvider = true,
  implementationProvider = true,
  referencesProvider = true,
  documentHighlightProvider = true,
  documentSymbolProvider = true,
  renameProvider = { prepareProvider = true },
  codeActionProvider = { resolveProvider = true },
  executeCommandProvider = { commands = { "quilt.execute" } },
}

local function notify(msg, level)
  vim.notify("quilt: " .. msg, level or vim.log.levels.INFO)
end

local function is_nil(value)
  return value == nil or value == vim.NIL
end

local function uri_from_buf(buf)
  if uri_api and uri_api.from_buf then
    return uri_api.from_buf(buf)
  end
  return vim.uri_from_bufnr(buf)
end

local function uri_to_buf(uri)
  if type(uri) ~= "string" then
    return nil
  end
  local ok, buf
  if uri_api and uri_api.to_buf then
    ok, buf = pcall(uri_api.to_buf, uri)
  else
    ok, buf = pcall(vim.uri_to_bufnr, uri)
  end
  return ok and buf or nil
end

local function uri_to_fname(uri)
  if uri_api and uri_api.to_fname then
    return uri_api.to_fname(uri)
  end
  return vim.uri_to_fname(uri)
end

local function encoding(client)
  return client.offset_encoding or "utf-16"
end

local function line_at(buf, row)
  if not buf or not api.nvim_buf_is_valid(buf) then
    return ""
  end
  if not api.nvim_buf_is_loaded(buf) then
    vim.fn.bufload(buf)
  end
  return api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
end

local function to_encoding(line, enc, byte_col)
  byte_col = math.max(0, math.min(byte_col or 0, #line))
  if not enc or enc == "utf-8" then
    return byte_col
  end
  local ok, out = pcall(vim.str_utfindex, line, enc, byte_col, false)
  if ok and type(out) == "number" then
    return out
  end
  return byte_col
end

local function from_encoding(line, enc, char_col)
  char_col = math.max(0, char_col or 0)
  if not enc or enc == "utf-8" then
    return math.min(char_col, #line)
  end
  local ok, out = pcall(vim.str_byteindex, line, enc, char_col, false)
  if ok and type(out) == "number" then
    return math.max(0, math.min(out, #line))
  end
  return math.min(char_col, #line)
end

local function source_position(client, src, row, byte_col)
  return {
    line = row,
    character = to_encoding(line_at(src, row), encoding(client), byte_col),
  }
end

local function source_position_params(e, client, byte_col)
  return {
    textDocument = { uri = uri_from_buf(e.src) },
    position = source_position(client, e.src, e.src_row, byte_col),
  }
end

local function range_to_bytes(src, range, enc)
  if type(range) ~= "table" or type(range.start) ~= "table" or type(range["end"]) ~= "table" then
    return nil
  end
  return {
    start = {
      line = range.start.line,
      character = from_encoding(line_at(src, range.start.line), enc, range.start.character),
    },
    ["end"] = {
      line = range["end"].line,
      character = from_encoding(line_at(src, range["end"].line), enc, range["end"].character),
    },
  }
end

local function span_at(model, src, src_row)
  local q = model:to_quilt(src, src_row)
  if not q then
    return nil
  end
  local span, found_row = model:locate(q)
  if not span or span.src ~= src or found_row ~= src_row then
    return nil
  end
  return span, q
end

local function map_range(model, src, byte_range)
  if type(byte_range) ~= "table" or type(byte_range.start) ~= "table" or type(byte_range["end"]) ~= "table" then
    return nil
  end
  local start_row = byte_range.start.line
  local end_row = byte_range["end"].line
  local span, qstart = span_at(model, src, start_row)
  if not span then
    return nil
  end
  local line = line_at(src, start_row)
  local start_char = math.max(0, math.min(byte_range.start.character, #line))
  local span_last = span.src_start + span.count - 1
  local qend
  local end_char
  if end_row >= start_row and end_row <= span_last then
    local q = model:to_quilt(src, end_row)
    if q then
      qend = q
      local end_line = line_at(src, end_row)
      end_char = math.max(0, math.min(byte_range["end"].character, #end_line))
    end
  end
  if not qend then
    qend = span.q_start + span.count - 1
    end_char = #line_at(src, span_last)
  end
  if qend == qstart and end_char < start_char then
    end_char = start_char
  end
  return {
    start = { line = qstart, character = start_char },
    ["end"] = { line = qend, character = end_char },
  }
end

local function map_source_range(model, src, range, enc)
  local bytes = range_to_bytes(src, range, enc)
  if not bytes then
    return nil
  end
  return map_range(model, src, bytes)
end

local function location_parts(loc)
  if type(loc) ~= "table" or loc == vim.NIL then
    return nil
  end
  local uri = loc.uri or loc.targetUri
  local range = loc.range or loc.targetSelectionRange or loc.targetRange
  if type(uri) ~= "string" or type(range) ~= "table" then
    return nil
  end
  return uri, range
end

local function map_location(loc, model, qbuf, enc)
  local uri, range = location_parts(loc)
  if not uri then
    return nil
  end
  local target = uri_to_buf(uri)
  if not target or not api.nvim_buf_is_valid(target) then
    return { uri = uri, range = range }
  end
  local bytes = range_to_bytes(target, range, enc)
  if not bytes then
    return { uri = uri, range = range }
  end
  local mapped = map_range(model, target, bytes)
  if mapped then
    return { uri = uri_from_buf(qbuf), range = mapped }
  end
  return { uri = uri, range = bytes }
end

local function location_list(result)
  if type(result) ~= "table" or result == vim.NIL then
    return {}
  end
  if result.uri or result.targetUri then
    local uri, range = location_parts(result)
    if uri then
      return { { uri = uri, range = range } }
    end
    return {}
  end
  local out = {}
  for _, loc in ipairs(result) do
    local uri, range = location_parts(loc)
    if uri then
      table.insert(out, { uri = uri, range = range })
    end
  end
  return out
end

local function request_clients(clients, method, params_fn, bufnr, cb)
  local entries = {}
  local pending = #clients
  local finished = false
  local function finish()
    if finished then
      return
    end
    finished = true
    cb(entries)
  end
  local function add(entry)
    table.insert(entries, entry)
    pending = pending - 1
    if pending == 0 then
      finish()
    end
  end
  for _, client in ipairs(clients) do
    local params = params_fn(client)
    local responded = false
    local function on_result(err, result)
      if responded then
        return
      end
      responded = true
      add({
        client = client,
        err = is_nil(err) and nil or err,
        result = result,
      })
    end
    local ok, request_err = pcall(client.request, client, method, params, on_result, bufnr)
    if not ok and not responded then
      responded = true
      add({
        client = client,
        err = request_err,
        result = nil,
      })
    end
  end
end

local function first_error(entries)
  for _, entry in ipairs(entries) do
    if entry.err then
      return entry.err
    end
  end
end

local function resolve_entry(params)
  if type(params) ~= "table" or type(params.textDocument) ~= "table" then
    return nil
  end
  local qbuf = uri_to_buf(params.textDocument.uri)
  if not qbuf or not api.nvim_buf_is_valid(qbuf) then
    return nil
  end
  local model = models[qbuf]
  if not model then
    return nil
  end
  return { qbuf = qbuf, model = model }
end

local function resolve_position(params)
  local e = resolve_entry(params)
  if not e or type(params.position) ~= "table" then
    return nil
  end
  local span, src_row = e.model:locate(params.position.line)
  if not span then
    return nil
  end
  e.span = span
  e.src = span.src
  e.src_row = src_row
  return e
end

local function resolve_range(params)
  local e = resolve_entry(params)
  if not e or type(params.range) ~= "table" then
    return nil
  end
  local span, src_row = e.model:locate(params.range.start.line)
  if not span then
    return nil
  end
  e.span = span
  e.src = span.src
  e.src_row = src_row
  return e
end

local function clients_for(e, method)
  return vim.lsp.get_clients({ bufnr = e.src, method = method })
end

local function transform_hover(result, e, client)
  if type(result) ~= "table" or result == vim.NIL or is_nil(result.contents) then
    return nil
  end
  local out = {}
  for k, v in pairs(result) do
    out[k] = v
  end
  if type(result.range) == "table" then
    local mapped = map_source_range(e.model, e.src, result.range, encoding(client))
    out.range = mapped
  end
  return out
end

local function make_locations_handler(method)
  return function(params, respond)
    local e = resolve_position(params)
    if not e then
      return respond(nil, nil)
    end
    local clients = clients_for(e, method)
    if #clients == 0 then
      return respond(nil, nil)
    end
    request_clients(
      clients,
      method,
      function(client)
        local p = source_position_params(e, client, params.position.character)
        if method == "textDocument/references" then
          if type(params.context) == "table" and params.context ~= vim.NIL then
            p.context = params.context
          else
            p.context = { includeDeclaration = true }
          end
        end
        return p
      end,
      e.src,
      function(entries)
        local out = {}
        for _, entry in ipairs(entries) do
          if not entry.err then
            for _, loc in ipairs(location_list(entry.result)) do
              local mapped = map_location(loc, e.model, e.qbuf, encoding(entry.client))
              if mapped then
                table.insert(out, mapped)
              end
            end
          end
        end
        if #out == 0 then
          respond(first_error(entries), nil)
        else
          respond(nil, out)
        end
      end
    )
  end
end

server_handlers["textDocument/hover"] = function(params, respond)
  local e = resolve_position(params)
  if not e then
    return respond(nil, nil)
  end
  local clients = clients_for(e, "textDocument/hover")
  if #clients == 0 then
    return respond(nil, nil)
  end
  request_clients(
    clients,
    "textDocument/hover",
    function(client)
      return source_position_params(e, client, params.position.character)
    end,
    e.src,
    function(entries)
      for _, entry in ipairs(entries) do
        if not entry.err then
          local out = transform_hover(entry.result, e, entry.client)
          if out then
            return respond(nil, out)
          end
        end
      end
      respond(first_error(entries), nil)
    end
  )
end

server_handlers["textDocument/definition"] = make_locations_handler("textDocument/definition")
server_handlers["textDocument/declaration"] = make_locations_handler("textDocument/declaration")
server_handlers["textDocument/typeDefinition"] = make_locations_handler("textDocument/typeDefinition")
server_handlers["textDocument/implementation"] = make_locations_handler("textDocument/implementation")
server_handlers["textDocument/references"] = make_locations_handler("textDocument/references")

server_handlers["textDocument/documentHighlight"] = function(params, respond)
  local e = resolve_position(params)
  if not e then
    return respond(nil, nil)
  end
  local method = "textDocument/documentHighlight"
  local clients = clients_for(e, method)
  if #clients == 0 then
    return respond(nil, nil)
  end
  request_clients(
    clients,
    method,
    function(client)
      return source_position_params(e, client, params.position.character)
    end,
    e.src,
    function(entries)
      local out = {}
      for _, entry in ipairs(entries) do
        if not entry.err and type(entry.result) == "table" and entry.result ~= vim.NIL then
          local list = entry.result.range and not entry.result[1] and { entry.result } or entry.result
          for _, hl in ipairs(list) do
            if type(hl) == "table" and type(hl.range) == "table" then
              local mapped = map_source_range(e.model, e.src, hl.range, encoding(entry.client))
              if mapped then
                table.insert(out, { range = mapped, kind = hl.kind })
              end
            end
          end
        end
      end
      if #out == 0 then
        respond(first_error(entries), nil)
      else
        respond(nil, out)
      end
    end
  )
end

local function map_document_symbols(model, src, symbols, enc, out)
  local function map_one(sym)
    if type(sym) ~= "table" then
      return {}
    end
    local selection = sym.selectionRange or sym.range
    local mapped_selection = selection and map_source_range(model, src, selection, enc)
    local children = {}
    if type(sym.children) == "table" then
      for _, child in ipairs(sym.children) do
        for _, mapped_child in ipairs(map_one(child)) do
          table.insert(children, mapped_child)
        end
      end
    end
    if not mapped_selection then
      return children
    end
    local copy = {}
    for k, v in pairs(sym) do
      if k ~= "children" and k ~= "range" and k ~= "selectionRange" then
        copy[k] = v
      end
    end
    copy.selectionRange = mapped_selection
    if sym.range then
      copy.range = map_source_range(model, src, sym.range, enc) or mapped_selection
    else
      copy.range = mapped_selection
    end
    if #children > 0 then
      copy.children = children
    end
    return { copy }
  end
  for _, sym in ipairs(symbols) do
    for _, mapped_symbol in ipairs(map_one(sym)) do
      table.insert(out, mapped_symbol)
    end
  end
end

server_handlers["textDocument/documentSymbol"] = function(params, respond)
  local e = resolve_entry(params)
  if not e then
    return respond(nil, nil)
  end
  local method = "textDocument/documentSymbol"
  local items = {}
  local seen = {}
  for _, span in ipairs(e.model:spans()) do
    for _, client in ipairs(vim.lsp.get_clients({ bufnr = span.src, method = method })) do
      local key = tostring(client.id) .. ":" .. tostring(span.src)
      if not seen[key] then
        seen[key] = true
        table.insert(items, { client = client, src = span.src })
      end
    end
  end
  if #items == 0 then
    return respond(nil, nil)
  end
  local entries = {}
  local pending = #items
  local function finish()
    local out = {}
    local qbuf_uri = uri_from_buf(e.qbuf)
    for _, entry in ipairs(entries) do
      if not entry.err and type(entry.result) == "table" and entry.result ~= vim.NIL then
        local result = entry.result
        local list = result
        if result.selectionRange or result.location then
          list = { result }
        end
        local enc = encoding(entry.client)
        for _, sym in ipairs(list) do
          if type(sym) == "table" then
            if sym.location then
              local mapped = map_location(sym.location, e.model, e.qbuf, enc)
              if mapped and mapped.uri == qbuf_uri then
                local copy = {}
                for k, v in pairs(sym) do
                  copy[k] = v
                end
                copy.location = { uri = mapped.uri, range = mapped.range }
                table.insert(out, copy)
              end
            else
              map_document_symbols(e.model, entry.src, { sym }, enc, out)
            end
          end
        end
      end
    end
    if #out == 0 then
      respond(first_error(entries), nil)
    else
      respond(nil, out)
    end
  end
  for _, item in ipairs(items) do
    local responded = false
    local function on_result(err, result)
      if responded then
        return
      end
      responded = true
      table.insert(entries, {
        client = item.client,
        src = item.src,
        err = is_nil(err) and nil or err,
        result = result,
      })
      pending = pending - 1
      if pending == 0 then
        finish()
      end
    end
    local request_params = { textDocument = { uri = uri_from_buf(item.src) } }
    local ok, request_err = pcall(item.client.request, item.client, method, request_params, on_result, item.src)
    if not ok and not responded then
      responded = true
      table.insert(entries, {
        client = item.client,
        src = item.src,
        err = request_err,
        result = nil,
      })
      pending = pending - 1
      if pending == 0 then
        finish()
      end
    end
  end
end

local function qbuf_word_range(qbuf, row, col)
  local line = line_at(qbuf, row)
  col = math.max(0, math.min(col, #line))
  local left = vim.fn.matchstrpos(line:sub(1, col), [[\k*$]])
  local right = vim.fn.matchstrpos(line:sub(col + 1), [[^\k*]])
  local lword = type(left) == "table" and left[1] or ""
  local rword = type(right) == "table" and right[1] or ""
  local word = lword .. rword
  if word == "" then
    return nil
  end
  local start = col - #lword
  return {
    start = { line = row, character = start },
    ["end"] = { line = row, character = start + #word },
  },
    word
end

server_handlers["textDocument/prepareRename"] = function(params, respond)
  local e = resolve_position(params)
  if not e then
    return respond(nil, nil)
  end
  local method = "textDocument/prepareRename"
  local clients = clients_for(e, method)
  local client = clients[1]
  if not client then
    if #clients_for(e, "textDocument/rename") == 0 then
      return respond(nil, nil)
    end
    local range, word = qbuf_word_range(e.qbuf, params.position.line, params.position.character)
    if not range then
      return respond(nil, nil)
    end
    return respond(nil, { range = range, placeholder = word })
  end
  local p = source_position_params(e, client, params.position.character)
  client:request(method, p, function(err, result)
    if not is_nil(err) then
      return respond(err, nil)
    end
    if type(result) ~= "table" or result == vim.NIL then
      return respond(nil, nil)
    end
    local range = result.range
    if not range and result.start and result["end"] then
      range = result
    end
    if not range then
      return respond(nil, nil)
    end
    local mapped = map_source_range(e.model, e.src, range, encoding(client))
    if not mapped then
      return respond(nil, nil)
    end
    if result.range or result.placeholder then
      return respond(nil, { range = mapped, placeholder = result.placeholder })
    end
    respond(nil, mapped)
  end, e.src)
end

local function convert_text_edit(edit, enc, uri)
  if type(edit) ~= "table" or type(edit.range) ~= "table" then
    return edit
  end
  local buf = uri_to_buf(uri)
  if not buf or not api.nvim_buf_is_valid(buf) then
    return edit
  end
  local range = range_to_bytes(buf, edit.range, enc)
  if not range then
    return edit
  end
  local copy = {}
  for k, v in pairs(edit) do
    copy[k] = v
  end
  copy.range = range
  return copy
end

local function convert_workspace_edit(edit, enc)
  if type(edit) ~= "table" or edit == vim.NIL then
    return edit
  end
  local out = {}
  for k, v in pairs(edit) do
    if k == "changes" and type(v) == "table" then
      local changes = {}
      for uri, edits in pairs(v) do
        local list = {}
        for _, text_edit in ipairs(edits or {}) do
          table.insert(list, convert_text_edit(text_edit, enc, uri))
        end
        changes[uri] = list
      end
      out.changes = changes
    elseif k == "documentChanges" and type(v) == "table" then
      local list = {}
      for _, change in ipairs(v) do
        if type(change) == "table" and type(change.textDocument) == "table" and change.edits then
          local td = {}
          for tk, tv in pairs(change.textDocument) do
            td[tk] = tv
          end
          local edits = {}
          for _, text_edit in ipairs(change.edits) do
            table.insert(edits, convert_text_edit(text_edit, enc, td.uri))
          end
          local copy = { textDocument = td, edits = edits }
          for ck, cv in pairs(change) do
            if ck ~= "textDocument" and ck ~= "edits" then
              copy[ck] = cv
            end
          end
          table.insert(list, copy)
        else
          table.insert(list, change)
        end
      end
      out.documentChanges = list
    else
      out[k] = v
    end
  end
  return out
end

server_handlers["textDocument/rename"] = function(params, respond)
  local e = resolve_position(params)
  if not e then
    return respond(nil, nil)
  end
  local method = "textDocument/rename"
  local clients = clients_for(e, method)
  local client = clients[1]
  if not client then
    return respond(nil, nil)
  end
  local p = source_position_params(e, client, params.position.character)
  p.newName = params.newName
  client:request(method, p, function(err, result)
    if not is_nil(err) then
      return respond(err, nil)
    end
    if type(result) ~= "table" or result == vim.NIL then
      return respond(nil, nil)
    end
    local ok, converted = pcall(convert_workspace_edit, result, encoding(client))
    if not ok then
      return respond({ code = -32603, message = tostring(converted) }, nil)
    end
    respond(nil, converted)
  end, e.src)
end

local function qbuf_range_to_source(e, client, range)
  if type(range) ~= "table" or type(range.start) ~= "table" or type(range["end"]) ~= "table" then
    return nil
  end
  local span, src_row = e.model:locate(range.start.line)
  if not span or span.src ~= e.src then
    return nil
  end
  local enc = encoding(client)
  local start_line = line_at(e.src, src_row)
  local start_char = to_encoding(start_line, enc, range.start.character)
  local end_row
  local end_char
  local end_span, end_src_row = e.model:locate(range["end"].line)
  if end_span and end_span.id == span.id then
    end_row = end_src_row
    local end_line = line_at(e.src, end_row)
    end_char = to_encoding(end_line, enc, range["end"].character)
  else
    end_row = span.src_start + span.count - 1
    local end_line = line_at(e.src, end_row)
    end_char = to_encoding(end_line, enc, #end_line)
  end
  return {
    start = { line = src_row, character = start_char },
    ["end"] = { line = end_row, character = end_char },
  }
end

local function transform_code_action(action, client, e)
  if type(action) ~= "table" then
    return nil
  end
  local source_id = client.id
  local orig_cmd
  if type(action.command) == "table" then
    orig_cmd = action.command
  elseif type(action.command) == "string" then
    orig_cmd = {
      title = action.title,
      command = action.command,
      arguments = action.arguments,
    }
  end
  if orig_cmd and action.edit == nil and type(action.command) == "string" then
    return {
      title = action.title,
      command = "quilt.execute",
      arguments = { source_id, orig_cmd, e.src },
    }
  end
  local out = {}
  for k, v in pairs(action) do
    out[k] = v
  end
  if action.edit ~= nil and action.edit ~= vim.NIL then
    out.edit = convert_workspace_edit(action.edit, encoding(client))
  end
  if orig_cmd then
    out.command = {
      title = orig_cmd.title or action.title,
      command = "quilt.execute",
      arguments = { source_id, orig_cmd, e.src },
    }
    out.arguments = nil
  end
  out.data = {
    _quilt = {
      source_id = source_id,
      src = e.src,
      action = action,
    },
  }
  return out
end

server_handlers["textDocument/codeAction"] = function(params, respond)
  local e = resolve_range(params)
  if not e then
    return respond(nil, nil)
  end
  local method = "textDocument/codeAction"
  local clients = clients_for(e, method)
  if #clients == 0 then
    return respond(nil, nil)
  end
  local context = {}
  if type(params.context) == "table" and params.context ~= vim.NIL then
    if params.context.triggerKind ~= nil then
      context.triggerKind = params.context.triggerKind
    end
    if params.context.only ~= nil then
      context.only = params.context.only
    end
  end
  local diagnostics = {}
  for _, d in ipairs(vim.diagnostic.get(e.src, { lnum = e.src_row })) do
    local lsp_d = d.user_data and d.user_data.lsp
    if lsp_d then
      table.insert(diagnostics, lsp_d)
    end
  end
  context.diagnostics = diagnostics
  request_clients(
    clients,
    method,
    function(client)
      local range = qbuf_range_to_source(e, client, params.range)
      if not range then
        return nil
      end
      local ctx = {}
      for k, v in pairs(context) do
        ctx[k] = v
      end
      ctx.diagnostics = context.diagnostics
      return {
        textDocument = { uri = uri_from_buf(e.src) },
        range = range,
        context = ctx,
      }
    end,
    e.src,
    function(entries)
      local out = {}
      for _, entry in ipairs(entries) do
        if not entry.err and type(entry.result) == "table" and entry.result ~= vim.NIL then
          local result = entry.result
          local list = result
          if result.title and result.command then
            list = { result }
          end
          for _, action in ipairs(list) do
            local transformed = transform_code_action(action, entry.client, e)
            if transformed then
              table.insert(out, transformed)
            end
          end
        end
      end
      if #out == 0 then
        respond(first_error(entries), nil)
      else
        respond(nil, out)
      end
    end
  )
end

server_handlers["codeAction/resolve"] = function(action, respond)
  if type(action) ~= "table" or action == vim.NIL then
    return respond(nil, action)
  end
  local data = action.data
  local info = type(data) == "table" and data._quilt
  if type(info) ~= "table" then
    return respond(nil, action)
  end
  local client = vim.lsp.get_client_by_id(info.source_id)
  if not client or not client:supports_method("codeAction/resolve") then
    return respond(nil, action)
  end
  client:request("codeAction/resolve", info.action, function(err, resolved)
    if not is_nil(err) then
      return respond(err, nil)
    end
    if type(resolved) ~= "table" or resolved == vim.NIL then
      return respond(nil, action)
    end
    local ok, transformed = pcall(transform_code_action, resolved, client, { src = info.src })
    if not ok then
      return respond({ code = -32603, message = tostring(transformed) }, nil)
    end
    respond(nil, transformed)
  end, info.src)
end

server_handlers["workspace/executeCommand"] = function(params, respond)
  if type(params) ~= "table" or params.command ~= "quilt.execute" then
    return respond({ code = -32602, message = "unknown command" }, nil)
  end
  local args = type(params.arguments) == "table" and params.arguments or {}
  local source_id, cmd, src = args[1], args[2], args[3]
  local client = type(source_id) == "number" and vim.lsp.get_client_by_id(source_id) or nil
  if not client or type(cmd) ~= "table" then
    return respond({ code = -32602, message = "invalid quilt command" }, nil)
  end
  if not src then
    src = next(client.attached_buffers or {})
  end
  if not src then
    return respond({ code = -32602, message = "source buffer not found" }, nil)
  end
  local ok, err = pcall(client.exec_cmd, client, cmd, { bufnr = src })
  if not ok then
    return respond({ code = -32603, message = tostring(err) }, nil)
  end
  respond(nil, vim.NIL)
end

local function normalize_error(err)
  if is_nil(err) then
    return nil
  end
  if type(err) == "table" then
    return err
  end
  return { code = -32603, message = tostring(err) }
end

local function make_cmd(dispatchers)
  local closing = false
  local request_id = 0
  local rpc = {}
  function rpc.request(method, params, callback)
    request_id = request_id + 1
    if method == "initialize" then
      callback(nil, {
        capabilities = vim.deepcopy(capabilities),
        serverInfo = { name = "quilt" },
      })
      return true, request_id
    end
    if method == "shutdown" then
      callback(nil, vim.NIL)
      return true, request_id
    end
    local handler = server_handlers[method]
    if not handler then
      callback({ code = -32601, message = "method not found: " .. tostring(method) }, nil)
      return true, request_id
    end
    local responded = false
    local function respond(err, result)
      if responded then
        return
      end
      responded = true
      callback(normalize_error(err), result)
    end
    local ok, err = pcall(handler, params, respond)
    if not ok and not responded then
      respond({ code = -32603, message = tostring(err) }, nil)
    end
    return true, request_id
  end
  function rpc.notify(method)
    if method == "exit" then
      if not closing then
        closing = true
        dispatchers.on_exit(0, 0)
      end
    end
    return true
  end
  function rpc.is_closing()
    return closing
  end
  function rpc.terminate()
    if not closing then
      closing = true
      dispatchers.on_exit(0, 0)
    end
  end
  return rpc
end

local function get_client()
  if not client_id then
    return nil
  end
  local client = vim.lsp.get_client_by_id(client_id)
  if not client or (client.is_stopped and client:is_stopped()) then
    client_id = nil
    return nil
  end
  return client
end

local function stop_client()
  local id = client_id
  client_id = nil
  if not id then
    return
  end
  local client = vim.lsp.get_client_by_id(id)
  if client and not (client.is_stopped and client:is_stopped()) and not client._is_stopping then
    client:stop(true)
  end
end

---Attach the in-process LSP server to a quilt buffer.
---@param qbuf integer
---@param model quilt.Model
function M.attach(qbuf, model)
  models[qbuf] = model
  if not get_client() then
    local id = vim.lsp.start({
      name = "quilt",
      cmd = make_cmd,
      workspace_required = false,
    }, {
      attach = false,
      reuse_client = function()
        return false
      end,
    })
    assert(id, "quilt: failed to start the in-process LSP client")
    client_id = id
    get_client()
  end
  vim.lsp.buf_attach_client(qbuf, client_id)
end

---Detach a quilt buffer from the in-process LSP server.
---@param qbuf integer
function M.detach(qbuf)
  models[qbuf] = nil
  local client = get_client()
  if client and client.attached_buffers[qbuf] then
    pcall(vim.lsp.buf_detach_client, qbuf, client_id)
  end
  if next(models) == nil then
    stop_client()
  end
end

---Return source references as quilt hits. Used by :Quilt refs.
---@param pos quilt.Pos
---@param cb fun(hits: quilt.Hit[]?, err: string?)
function M.references(pos, cb)
  local method = "textDocument/references"
  local clients = vim.lsp.get_clients({ bufnr = pos.src, method = method })
  if #clients == 0 then
    notify("no LSP client supports " .. method, vim.log.levels.WARN)
    return cb(nil, "no LSP client supports " .. method)
  end
  local hits, pending, failed = {}, #clients, nil
  for _, client in ipairs(clients) do
    local params = {
      textDocument = { uri = uri_from_buf(pos.src) },
      position = source_position(client, pos.src, pos.row, pos.col),
      context = { includeDeclaration = true },
    }
    client:request(method, params, function(err, result)
      if not is_nil(err) then
        failed = type(err) == "table" and (err.message or "request failed") or tostring(err)
      end
      for _, loc in ipairs(location_list(result)) do
        local s, e = loc.range.start, loc.range["end"]
        local end_row = e.line + ((e.character == 0 and e.line > s.line) and 0 or 1)
        table.insert(hits, {
          path = uri_to_fname(loc.uri),
          row = s.line,
          end_row = math.max(end_row, s.line + 1),
        })
      end
      pending = pending - 1
      if pending == 0 then
        if #hits == 0 and failed then
          return cb(nil, failed)
        end
        cb(hits)
      end
    end, pos.src)
  end
end

return M
