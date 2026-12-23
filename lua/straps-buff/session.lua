local M = {}
local sessions = {}
local serial = 0
local total_bytes = 0
local generation
local limits = {
  response = 64 * 1024, snapshot = 1024 * 1024, snapshots = 4, rows = 200,
  source = 64 * 1024, result = 256 * 1024, inline = 8000, history = 128, age = 600,
  handles = 4096, logs = 2000, log_bytes = 2 * 1024 * 1024,
  client = 16 * 1024 * 1024, global = 64 * 1024 * 1024,
}
M.limits = limits

local function now()
  return vim.uv.hrtime() / 1e9
end

local function encoded(value)
  local ok, text = pcall(vim.json.encode, value)
  assert(ok, "straps-buff: result is not JSON-serializable")
  return text
end

local Session = {}
Session.__index = Session

function Session:touch(token)
  local item = self.items[token]
  if item then item.created = now() end
end

function Session:remove(token)
  local item = self.items[token]
  if not item then return false end
  self.items[token] = nil
  if item.reservation then self:remove(item.reservation) end
  self.bytes = self.bytes - item.bytes
  total_bytes = total_bytes - item.bytes
  if item.identity then
    self.reverse[item.value] = nil
    self.handle_count = self.handle_count - 1
  end
  return true
end

function Session:sweep()
  local cutoff = now() - limits.age
  for token, item in pairs(self.items) do
    if not item.reserved and item.kind ~= "observation" and item.created < cutoff then self:remove(token) end
  end
end

function M.dispose_observation(identity)
  for _, s in pairs(sessions) do
    local token = s.reverse[identity]
    if token and s.items[token] and s.items[token].kind == "observation" then s:remove(token) end
  end
end

function M.sweep()
  for _, s in pairs(sessions) do s:sweep() end
end

function M.generation(value)
  if value == nil then return end
  generation = value
  for _, s in pairs(sessions) do
    if s.generation ~= nil and s.generation ~= value then
      for token, item in pairs(s.items) do
        if item.kind ~= "operation" and not item.reserved then s:remove(token) end
      end
      s.current_tab = nil
    end
    s.generation = value
  end
end

local function renew(item)
  if item.identity and item.kind ~= "operation" then item.created = now() end
end
local large = { snapshot = true, list = true, compact = true, text = true, page_lines = true }
local capacities = { snapshot = limits.snapshots, compact = limits.snapshots, operation = limits.history,
  result = limits.history, text = 1, page_lines = 1 }

function Session:store(kind, value, identity, size)
  assert(not self.released, "straps-buff: session released")
  M.sweep()
  if identity and self.reverse[value] then
    local existing = self.reverse[value]
    renew(self.items[existing])
    return existing
  end
  local bytes = size or identity and 128 or kind == "result" and type(value) == "string" and #value
    or #encoded(value)
  local maximum = large[kind] and limits.snapshot or kind == "result" and limits.result or limits.client
  assert(bytes <= maximum, "straps-buff: " .. kind .. " exceeds retention limit")
  if kind == "list" then
    local entries, reclaimed = {}, 0
    for token, item in pairs(self.items) do
      if item.kind == "list" then entries[#entries + 1] = { token = token, bytes = item.bytes, serial = item.serial } end
    end
    table.sort(entries, function(a, b) return a.serial < b.serial end)
    local count = 0
    while #entries - count >= limits.snapshots or self.bytes + bytes - reclaimed > limits.client
      or total_bytes + bytes - reclaimed > limits.global do
      count = count + 1
      local item = entries[count]
      assert(item, "straps-buff: retention budget exhausted; release resources")
      reclaimed = reclaimed + item.bytes
    end
    for index = 1, count do self:remove(entries[index].token) end
  end
  local capacity = capacities[kind]
  if capacity then
    local entries = {}
    for token, item in pairs(self.items) do
      if item.kind == kind and not item.reserved then entries[#entries + 1] = { token = token, created = item.created } end
    end
    table.sort(entries, function(a, b) return a.created < b.created end)
    while #entries >= capacity do self:remove(table.remove(entries, 1).token) end
  end
  if identity and self.handle_count >= limits.handles then
    error("straps-buff: handle limit reached; release resources or wait for expiration")
  end
  assert(self.bytes + bytes <= limits.client and total_bytes + bytes <= limits.global,
    "straps-buff: retention budget exhausted; release resources")
  self.next_token = self.next_token + 1
  local token = self.prefix .. ":" .. kind .. ":" .. self.next_token
  self.items[token] = { kind = kind, value = value, bytes = bytes, created = now(), serial = self.next_token, identity = identity }
  self.bytes = self.bytes + bytes
  total_bytes = total_bytes + bytes
  if identity then self.reverse[value] = token; self.handle_count = self.handle_count + 1 end
  return token
end

function Session:bind(token, value)
  local item = assert(self.items[token], "straps-buff: reservation expired")
  local existing = self.reverse[value]
  if existing == token then item.reserved = nil; renew(item); return token end
  if existing then self:remove(token); renew(self.items[existing]); return existing end
  self.reverse[item.value] = nil
  item.value, item.reserved = value, nil
  self.reverse[value] = token
  renew(item)
  return token
end

function Session:resolve(token, kind)
  self:sweep()
  local item = self.items[token]
  assert(item and item.kind == kind, "straps-buff: expired, foreign, or invalid " .. kind
    .. " token; re-list with buff_inspect kind=tabs or take a new snapshot")
  renew(item)
  return item.value
end

function Session:check_sequence(value)
  assert(type(value) == "number" and value % 1 == 0 and value > self.last_sequence and value <= 9007199254740991,
    "straps-buff: sequence must be a strictly increasing safe positive integer; never retry an uncertain evaluation")
  return value
end

function Session:sequence(value)
  value = self:check_sequence(value or self.last_sequence + 1)
  self.last_sequence = value
  return value
end

function M.bound_row(row)
  local copy = vim.deepcopy(row)
  for _, key in ipairs({ "browser", "tab", "document", "node", "view" }) do copy[key] = row[key] end
  local truncated = {}
  local function shorten(value, path)
    for key, field in pairs(value) do
      local name = path == "" and tostring(key) or path .. "." .. key
      if type(field) == "string" and #encoded(field) > 8192 then
        local last = math.min(#field, 8190)
        while last > 0 do
          local byte = field:byte(last + 1)
          if byte and byte >= 128 and byte < 192 then last = last - 1
          elseif #encoded(field:sub(1, last)) > 8192 then last = math.floor(last / 2)
          else break end
        end
        value[key] = field:sub(1, last)
        truncated[#truncated + 1] = { field = name, original_bytes = #field, retained_bytes = last }
      elseif type(field) == "table" and key ~= "browser" and key ~= "tab" and key ~= "document"
        and key ~= "node" and key ~= "view" then shorten(field, name) end
    end
  end
  shorten(copy, "")
  if #truncated > 0 then copy.truncation = truncated end
  return copy
end

function Session:page(token, kind, offset, count)
  local value = self:resolve(token, kind)
  offset, count = offset or 1, count or limits.rows
  local rows = value.rows or value
  assert(type(rows) == "table" and vim.islist(rows), "straps-buff: retained value has no rows")
  assert(type(offset) == "number" and offset % 1 == 0 and offset >= 1
    and type(count) == "number" and count % 1 == 0 and count >= 1 and count <= limits.rows,
    "straps-buff: page offset must be positive and limit must be 1..200")
  local result = { token = token, offset = offset, total = #rows, rows = {}, untrusted = true,
    browser = value.browser, tab = value.tab, document = value.document, revision = value.revision }
  if kind == "snapshot" then
    result.truncated, result.limit, result.bytes = value.truncated, value.limit, value.bytes
  end
  local bytes = #encoded(result)
  for index = offset, math.min(#rows, offset + count - 1) do
    local size = #encoded(rows[index]) + 1
    if bytes + size > math.floor(limits.response / 4) - 1024 then
      if #result.rows == 0 then error("straps-buff: row exceeds response limit") end
      break
    end
    result.rows[#result.rows + 1] = rows[index]
    bytes = bytes + size
  end
  local next_row = offset + #result.rows
  if next_row <= #rows then result.next_offset, result.cursor = next_row, next_row end
  return result
end

function Session:release()
  if self.released then return end
  self.released = true
  for token in pairs(self.items) do self:remove(token) end
  self.unsubscribe()
  self.client:release()
end

vim.api.nvim_create_autocmd("User", { pattern = "BuffLifecycle", callback = function(event)
  M.generation(event.data and event.data.generation)
end })

function M.get(bufnr, api)
  assert(type(bufnr) == "number" and vim.api.nvim_buf_is_valid(bufnr), "straps-buff: valid Straps session required")
  if sessions[bufnr] and not sessions[bufnr].released then return sessions[bufnr] end
  local previous = sessions[bufnr]
  local last_sequence = previous and previous.last_sequence or 0
  serial = serial + 1
  local self = setmetatable({ prefix = "b" .. serial, items = {}, reverse = {}, forgotten = {}, bytes = 0,
    next_token = 0, handle_count = 0, last_sequence = last_sequence, generation = generation, drive_refs = previous and previous.drive_refs,
    seen_tabs = previous and previous.seen_tabs,
    dialog_mark = previous and previous.dialog_mark,
    tabs_unlisted = previous and previous.tabs_unlisted,
    client = api.client({ name = "straps:" .. bufnr, interaction = "noninteractive" }),
  }, Session)
  self.unsubscribe = self.client:on_observation_disposed(M.dispose_observation)
  sessions[bufnr] = self
  if not previous then
    vim.api.nvim_create_autocmd("BufWipeout", { buffer = bufnr, once = true, callback = function()
      if sessions[bufnr] then sessions[bufnr]:release() end
      sessions[bufnr] = nil
    end })
  end
  return self
end

local TARGET_TEXT, TARGET_URL = 200, 2048

local cut = require("straps-buff.label")

local function listed_tabs(s)
  local ok, listed = pcall(s.client.inspect, s.client, { kind = "tabs" })
  return ok and type(listed) == "table" and type(listed.tabs) == "table" and listed.tabs or {}
end

local function tab_label(rows, identity, handle)
  for _, row in ipairs(rows) do
    if identity ~= nil and row.tab == identity then
      return { handle = handle, url = cut(row.url, TARGET_URL), title = cut(row.title, TARGET_TEXT) }
    end
  end
end

local function named_tab(s, rows, handle)
  local item = type(handle) == "string" and s.items[handle] or nil
  if item and item.kind == "tab" then return tab_label(rows, item.value, handle), item.value end
end

local function current_tab(s, rows)
  local label, identity = tab_label(rows, s.current_tab), s.current_tab
  if not label and #rows == 1 then label, identity = tab_label(rows, rows[1].tab), rows[1].tab end
  if not label then return nil end
  label.handle, label.current = s.reverse[identity], true
  return label, identity
end

local function compact_targets(s, input, drive)
  local rows, tab, identity = listed_tabs(s), nil, nil
  if input.tab ~= nil then tab, identity = named_tab(s, rows, input.tab)
  elseif input.new_tab ~= true then tab, identity = current_tab(s, rows) end
  if not tab then return nil end
  local labels = {}
  for _, item in pairs(s.items) do
    if item.kind == "compact" and item.value.tab == identity then labels = item.value.labels end
  end
  local nodes, seen = {}, {}
  local steps = type(input.steps) == "table" and input.steps or { input }
  for _, step in ipairs(steps) do
    local ref = type(step) == "table" and type(step.ref) == "string" and step.ref or nil
    local label = ref and not seen[ref] and labels[drive.ref_number(ref)]
    if label then
      seen[ref] = true
      nodes[#nodes + 1] = { handle = ref, role = cut(label.role, TARGET_TEXT), name = cut(label.name, TARGET_TEXT),
        url = cut(label.url, TARGET_URL) }
    end
  end
  return { tab = tab, nodes = #nodes > 0 and nodes or nil }
end

function M.targets(bufnr, input, name)
  local s = sessions[bufnr]
  if not s or s.released or type(input) ~= "table" then return nil end
  s:sweep()
  local drive = require("straps-buff.drive")
  if name ~= nil and drive.names[name] then return compact_targets(s, input, drive) end
  if type(input.target) ~= "table" then return nil end
  local out, tab, node = {}, input.target.tab, input.target.node
  out.tab = named_tab(s, listed_tabs(s), tab)
  if not out.tab then return nil end
  local newest, document = nil, input.target.document
  for _, snapshot in pairs(type(node) == "string" and s.items or {}) do
    local page = snapshot.kind == "snapshot" and snapshot.value.tab == tab and (document == nil or snapshot.value.document == document)
    if page and type(snapshot.value.rows) == "table" and (not newest or snapshot.created > newest.created) then
      for _, row in ipairs(snapshot.value.rows) do
        if row.node == node then newest = { created = snapshot.created, row = row } end
      end
    end
  end
  if newest then
    out.node = { handle = node, role = cut(newest.row.role, TARGET_TEXT), name = cut(newest.row.name, TARGET_TEXT),
      url = cut(newest.row.url, TARGET_URL) }
  end
  return next(out) and out or nil
end

function M.release(bufnr)
  local session = sessions[bufnr]
  if session then session:release() end
end

function M.encode(value)
  local text = encoded(value)
  assert(#text <= limits.response, "straps-buff: response exceeds 64KiB; request a smaller page")
  return text
end

return M
