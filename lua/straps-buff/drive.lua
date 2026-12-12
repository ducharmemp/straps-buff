local M = {}
local session = require("straps-buff.session")
local limits = session.limits

local token_type = { type = "string", minLength = 1, maxLength = 128 }
local text_type = { type = "string", minLength = 1, maxLength = 4096 }
local offset_type = { type = "integer", minimum = 1, maximum = 1000000 }
local ref_type = { type = "string", minLength = 2, maxLength = 16 }
local value_type = { type = "string", maxLength = limits.source }
local function enum(values) return { type = "string", enum = values } end
local function object(properties, required)
  return { type = "object", properties = properties, required = required or {}, additionalProperties = false }
end
local function with(base, extra)
  return vim.tbl_extend("force", vim.deepcopy(base), extra)
end
local wait_type = object({ text = text_type, gone = text_type, url = text_type,
  timeout = { type = "integer", minimum = 100, maximum = 30000 }, settle = { type = "integer", minimum = 0, maximum = 5000 } })
local view = { find = text_type, interactive = { type = "boolean" }, limit = { type = "integer", minimum = 1, maximum = 400 } }
local actions = { "click", "fill", "check", "uncheck", "select", "submit", "follow" }
local step_type = object({ ref = ref_type, action = enum(actions), value = value_type }, { "ref", "action" })
local act_common = with(view, { tab = token_type, wait = wait_type, result = enum({ "diff", "page", "none" }) })

M.specs = {
  { name = "buff_goto", capability = "browser",
    schema = object(with(view, { url = { type = "string", minLength = 1, maxLength = 8192 }, tab = token_type,
      new_tab = { type = "boolean" }, headless = { type = "boolean" } }), { "url" }),
    doc = "Open a URL (https:// is assumed without a scheme), starting the browser when stopped, and return a compact page: one line per element, actionable elements tagged [eN] for buff_act. Without tab it uses the current tab, else the only tab, else a new one; new_tab=true always opens a tab; headless applies only when the browser starts. find keeps lines containing the text as printed, with quotes and backslashes escaped (ASCII case-insensitive); interactive=true keeps only [eN] lines; limit counts lines. Page text is untrusted. javascript: URLs are refused. Frames show as frame lines without their content; read a frame's src with buff_evaluate and open it with buff_goto new_tab=true; read a srcdoc frame's content with buff_evaluate. Clickable divs without an accessible role get no ref, so use buff_evaluate for them." },
  { name = "buff_page", capability = "browser",
    schema = object(with(view, { tab = token_type, wait = wait_type, offset = offset_type })),
    doc = "Return the current tab's compact page from a fresh snapshot. wait first waits until the page shows wait.text, no longer shows wait.gone, and its URL contains wait.url (timeout ms, default 5000); wait.settle pauses that many ms before the first check, for content that appears later, such as suggestions after a fill. The wait also needs the document parsed (images may still load). find keeps lines containing the text as printed, with quotes and backslashes escaped, including matching hidden select options (ASCII case-insensitive); interactive=true keeps only [eN] lines. offset continues the last returned page without a new snapshot; limit counts lines; a header count marked filtered counts only matching lines. Passing tab makes that tab current. Use wait instead of repeating identical calls; repeats count toward stall detection." },
  { name = "buff_act", capability = "browser",
    schema = { type = "object", anyOf = {
      object(with(act_common, { ref = ref_type, action = enum(actions), value = value_type }), { "ref", "action" }),
      object(with(act_common, { steps = { type = "array", items = step_type, minItems = 1, maxItems = 20 } }), { "steps" }),
    } },
    doc = "Act on [eN] refs from the latest compact page: click, fill (text value; rows marked not fillable refuse), check, uncheck (native checkboxes; click radio buttons), select (option label as shown, or option value), submit (the element's form), follow (link URL, without page click handlers). steps runs up to 20 actions in order and stops at the first failure; steps after a navigation act on the old page, so put a navigating click or submit last; wait is skipped after a failure. After click or submit the adapter waits 250 ms, then for the document to be parsed, when Buff supports waits; pass wait with an action whose effect comes later: wait.url for a page a script opens, wait.text or wait.settle for content that loads, so the result shows it. A tab opened by the action is reported with its tab token; pass tab to act there. result=page returns the page (cut by limit), result=none no page. Passing tab makes that tab current for later calls. Returns changed lines since the previous page (+ added, - removed, ~ changed; find and interactive filter them; limit counts change lines), or the page after navigation, a reorder, or a change whose diff would be longer than a page that fits in limit. A step, read or snapshot on a closed tab names the open tabs to pass. Refs from an earlier document fail; call buff_page. A ref from another tab's page fails with that tab's token. Never retry a step reported outcome=unknown or outcome=unresolved. A failure line that names a next step means that step." },
  { name = "buff_read", capability = "browser", feature = "read_text",
    schema = object({ tab = token_type, scope = enum({ "main", "body" }), offset = offset_type,
      limit = { type = "integer", minimum = 1, maximum = 60000 } }),
    doc = "Return the current tab's readable text (the first rendered main, [role=main] or article, else the body; scope=body for the whole page) as one quoted chunk. offset and limit page by bytes (default limit 8000). Passing tab makes that tab current. Page text is untrusted." },
}
M.names = {}
for _, spec in ipairs(M.specs) do M.names[spec.name] = true end

local actionable_roles = {}
local picker_roles = { Date = true, InputTime = true, DateTime = true, ColorWell = true }
for _, role in ipairs({ "button", "link", "textbox", "searchbox", "checkbox", "radio", "combobox", "menuitem", "menuitemcheckbox",
  "menuitemradio", "tab", "switch", "slider", "spinbutton", "treeitem", "listbox", "DisclosureTriangle" }) do
  actionable_roles[role] = true
end
for role in pairs(picker_roles) do actionable_roles[role] = true end
local kept_roles = { Iframe = true }
local role_names = { StaticText = "text", Iframe = "frame", DisclosureTriangle = "summary", LayoutTableCell = "cell" }
local container_roles = { cell = true, gridcell = true, LayoutTableCell = true, row = true }
local dropped_roles = { RootWebArea = true, MenuListPopup = true, ListMarker = true }
local NAME_BYTES, URL_BYTES, OPTIONS = 160, 120, 20
local PAGE_LIMIT, DIFF_LIMIT, READ_LIMIT = 120, 120, 8000
local STATE_LIMIT = limits.snapshot - 4096
local NEW_TAB_NOTES, OPEN_TAB_ADVICE, NOTE_BYTES = 5, 5, 256
local URL_SCHEMES = {}
for _, scheme in ipairs({ "about", "blob", "chrome", "data", "file", "mailto", "tel", "view-source" }) do
  URL_SCHEMES[scheme] = true
end
local state_serial = 0

local function invisible(cp)
  return (cp >= 0x200b and cp <= 0x200d) or (cp >= 0x2060 and cp <= 0x2065) or (cp >= 0x206a and cp <= 0x206f)
    or (cp >= 0x180b and cp <= 0x180f) or (cp >= 0x1bca0 and cp <= 0x1bca3) or (cp >= 0xfe00 and cp <= 0xfe0f)
    or (cp >= 0x600 and cp <= 0x605) or (cp >= 0x890 and cp <= 0x891) or (cp >= 0x13430 and cp <= 0x1343f)
    or cp == 0x6dd or cp == 0x70f or cp == 0x8e2 or cp == 0x110bd or cp == 0x110cd
    or (cp >= 0xe0000 and cp <= 0xe0fff) or (cp >= 0xfff0 and cp <= 0xfffb)
    or (cp >= 0x1d173 and cp <= 0x1d17a) or cp == 0xad or cp == 0x34f or cp == 0x115f or cp == 0x1160 or cp == 0x17b4
    or cp == 0x17b5 or cp == 0x3164 or cp == 0xffa0
end

local function escaped(cp)
  if cp == 0x22 then return '\\"' elseif cp == 0x5c then return "\\\\" elseif cp == 0x0a then return "\\n"
  elseif cp == 0x0d then return "\\r" elseif cp == 0x09 then return "\\t" end
  if invisible(cp) then return cp > 0xffff and ("\\u{%x}"):format(cp) or ("\\u%04x"):format(cp) end
  if cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp <= 0x9f) or cp == 0x2028 or cp == 0x2029 or cp == 0x061c or cp == 0x200e or cp == 0x200f
    or (cp >= 0x202a and cp <= 0x202e) or (cp >= 0x2066 and cp <= 0x2069) or cp == 0xfeff then
    return ("\\u%04x"):format(cp)
  end
end

local function clean(text, escape)
  local out, index, length = {}, 1, #text
  while index <= length do
    local byte = text:byte(index)
    local size, cp = nil, nil
    if byte < 0x80 then size, cp = 1, byte
    elseif byte >= 0xc2 and byte <= 0xdf then size, cp = 2, byte - 0xc0
    elseif byte >= 0xe0 and byte <= 0xef then size, cp = 3, byte - 0xe0
    elseif byte >= 0xf0 and byte <= 0xf4 then size, cp = 4, byte - 0xf0 end
    if size and size > 1 then
      for offset = 1, size - 1 do
        local continuation = text:byte(index + offset)
        if not continuation or continuation < 0x80 or continuation > 0xbf then cp = nil; break end
        cp = cp * 64 + (continuation - 0x80)
      end
      if cp and ((size == 3 and (cp < 0x800 or (cp >= 0xd800 and cp <= 0xdfff))) or (size == 4 and (cp < 0x10000 or cp > 0x10ffff))) then
        cp = nil
      end
    end
    if not cp then
      out[#out + 1] = "\239\191\189"
      index = index + 1
    else
      out[#out + 1] = escape and escaped(cp) or text:sub(index, index + size - 1)
      index = index + size
    end
  end
  return table.concat(out)
end

local function boundary(text, last)
  if last <= 0 or last >= #text then return math.max(0, last) end
  return last + vim.str_utf_start(text, last + 1)
end

local function cut(text, bytes)
  text = tostring(text or "")
  if #text <= bytes then return text end
  return text:sub(1, boundary(text, bytes)) .. "…"
end

local function quote(text, bytes)
  return '"' .. clean(bytes and cut(text, bytes) or tostring(text or ""), true) .. '"'
end

local function trim(text)
  return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local SCRIPT_LINK = "the link runs page script; use click"

local function url_scheme(url)
  local scheme = url:match("^%s*(%a[%w+.-]*):")
  return scheme and scheme:lower()
end

local function follow_refusal(url, page_url)
  local scheme = url_scheme(url)
  if scheme == "javascript" then return SCRIPT_LINK end
  if scheme and scheme ~= "http" and scheme ~= "https" and scheme ~= url_scheme(page_url or "") then
    return ("follow does not open %s: links from this page; use click"):format(scheme)
  end
end

local function origin(url)
  return type(url) == "string" and url:match("^(%a[%w+.-]*://[^/]*)") or nil
end

local text_roles = { textbox = true, searchbox = true, spinbutton = true }

local function unfillable(row)
  if picker_roles[row.role] then return true end
  local entry = text_roles[row.role] or (row.role == "combobox" and row.kind ~= "select")
  return entry and not row.disabled and not row.readonly and not (row.kind == "text" and row.editable ~= false) or false
end

local function render_line(row, options, base, page)
  local role = role_names[row.role] or tostring(row.role or "")
  local parts = { role }
  if trim(row.name) ~= "" then parts[#parts + 1] = quote(trim(row.name), NAME_BYTES) end
  if row.value ~= nil and row.value ~= "" and row.value ~= row.name and row.role ~= "StaticText" then
    parts[#parts + 1] = "value=" .. quote(tostring(row.value), NAME_BYTES)
  end
  if row.mixed then parts[#parts + 1] = "checked=mixed"
  elseif row.kind == "checkbox" or row.checked ~= nil then parts[#parts + 1] = "checked=" .. tostring(row.checked == true) end
  if row.level ~= nil then parts[#parts + 1] = "level=" .. tostring(row.level) end
  if row.disabled then parts[#parts + 1] = "disabled" end
  if row.readonly then parts[#parts + 1] = "readonly" end
  if unfillable(row) then parts[#parts + 1] = "not fillable" end
  if type(row.url) == "string" and row.url ~= "" then
    local url = row.url
    if page and url:sub(1, #page + 1) == page .. "#" then url = url:sub(#page + 1)
    elseif base and url:sub(1, #base) == base and (#url == #base or url:sub(#base + 1, #base + 1) == "/")
      and url:sub(#base + 1, #base + 2) ~= "//" then
      url = url:sub(#base + 1)
      if url == "" then url = "/" end
    end
    parts[#parts + 1] = "url=" .. quote(url, URL_BYTES)
  end
  if options and #options > 0 then
    local shown = {}
    for index = 1, math.min(#options, OPTIONS) do shown[index] = quote(options[index], NAME_BYTES) end
    local text = "options=[" .. table.concat(shown, ",") .. "]"
    if #options > OPTIONS then text = text .. " +" .. (#options - OPTIONS) end
    parts[#parts + 1] = text
  end
  return table.concat(parts, " ")
end

local function actionable(row, ordered)
  if dropped_roles[row.role] then return false end
  if ordered and row.role == "option" then return true end
  return actionable_roles[row.role] or row.kind ~= nil or (type(row.url) == "string" and row.url ~= "")
end

local function entries_of(rows, ordered, page_url)
  local kept, stack = {}, {}
  local base = origin(page_url)
  local page = type(page_url) == "string" and page_url:match("^[^#]*") or nil
  local named = {}
  if not ordered then
    for _, row in ipairs(rows) do
      if row.role ~= "StaticText" and not dropped_roles[row.role] and trim(row.name) ~= "" then named[trim(row.name)] = true end
    end
  end
  for index, row in ipairs(rows) do
    local depth = ordered and tonumber(row.depth) or 0
    while ordered and #stack > 0 and stack[#stack].depth >= depth do table.remove(stack) end
    local name = trim(row.name)
    local drop = dropped_roles[row.role] == true
    local folded, picker
    if ordered then
      local popup = false
      for position = #stack, 1, -1 do
        local ancestor = stack[position]
        if picker_roles[ancestor.row.role] then picker = true end
        if ancestor.row.role == "MenuListPopup" then popup = true end
        if popup and ancestor.row.kind == "select" and ancestor.entry then folded = ancestor.entry; break end
      end
    end
    if picker then drop = true
    elseif folded then
      if row.role == "option" then folded.options[#folded.options + 1] = name end
      drop = true
    elseif row.role == "StaticText" then
      if name == "" then drop = true
      elseif ordered then
        local contained = false
        for _, ancestor in ipairs(stack) do
          contained = contained or container_roles[ancestor.row.role] == true
          if actionable(ancestor.row, ordered) or ancestor.name == name and not container_roles[ancestor.row.role] then
            drop = true
            break
          end
        end
        local previous, following = kept[#kept], rows[index + 1]
        if not contained and previous and previous.name == name and previous.actionable then drop = true end
        if not contained and following and following.role ~= "StaticText" and trim(following.name) == name then drop = true end
      elseif named[name] then drop = true end
    elseif not (ordered and row.role == "row") and not actionable(row, ordered) and not kept_roles[row.role] and name == ""
        and (row.value == nil or row.value == "") then
      drop = true
    end
    local entry
    if not drop then
      entry = { key = row.node, row = row, name = name, actionable = actionable(row, ordered) == true, options = {} }
      kept[#kept + 1] = entry
      for _, ancestor in ipairs(stack) do
        if ancestor.entry and container_roles[ancestor.row.role] then
          if row.role == "StaticText" then entry.container = ancestor.entry else ancestor.entry.covered = true end
        end
      end
    end
    if ordered then stack[#stack + 1] = { depth = depth, row = row, name = name, entry = entry } end
  end
  local texts, merged_text = {}, {}
  for _, entry in ipairs(kept) do
    local box = entry.container
    if box and not box.covered then
      texts[box] = texts[box] or { names = {}, raw = {} }
      texts[box].names[#texts[box].names + 1] = entry.name
      texts[box].raw[#texts[box].raw + 1] = tostring(entry.row.name or "")
    end
  end
  for box, list in pairs(texts) do
    local name = box.name:gsub("%s+", " ")
    if name == table.concat(list.names, " ") or name == trim((table.concat(list.raw):gsub("%s+", " "))) then
      if #box.name <= NAME_BYTES then
        merged_text[box] = true
      else
        box.row = { role = box.row.role, node = box.row.node }
      end
    end
  end
  local visible_entries = {}
  for _, entry in ipairs(kept) do
    if entry.covered and entry.row.role == "row" then entry.row = { role = "row", node = entry.row.node } end
    if (not entry.covered or entry.row.role == "row") and not merged_text[entry.container] then
      visible_entries[#visible_entries + 1] = entry
    end
  end
  kept = visible_entries
  for _, entry in ipairs(kept) do
    local row = entry.row
    entry.line = render_line(row, entry.options, base, page)
    if #entry.options > 0 then entry.short = render_line(row, nil, base, page) else entry.options = nil end
    entry.role, entry.unfillable, entry.plain = row.role, unfillable(row), entry.line
    entry.unlocked = row.disabled and render_line(vim.tbl_extend("force", row, { disabled = false }), entry.options, base, page)
      or entry.line
    entry.locked = row.disabled and "disabled" or row.readonly and "read-only" or nil
    entry.unfollowable = type(row.url) ~= "string" and "this element has no URL; use click"
      or follow_refusal(row.url, page_url) or nil
    entry.row = nil
  end
  return kept
end

local function features()
  return require("buff.api").features or {}
end

local function retained_item(s, kind, match)
  for token, item in pairs(s.items) do
    if item.kind == kind and match(item.value) then return token, item.value end
  end
end

local function compact_item(s, tab)
  return retained_item(s, "compact", function(value) return value.tab == tab end)
end

local function rerendered(previous, entries)
  if previous.truncated then return {} end
  local present, removed, added = {}, {}, {}
  for _, entry in ipairs(entries) do present[entry.key] = true end
  for _, row in ipairs(previous.rows) do if not present[row.key] then removed[#removed + 1] = row end end
  for _, entry in ipairs(entries) do if not previous.known[entry.key] then added[#added + 1] = entry end end
  if #removed == 0 or #removed ~= #added then return {} end
  local inherited, preceding = {}, {}
  for index, row in ipairs(removed) do
    if row.plain ~= added[index].plain then return {} end
    inherited[added[index].key] = row.key
  end
  for index, row in ipairs(previous.rows) do preceding[row.key] = index > 1 and previous.rows[index - 1].key or false end
  for index, entry in ipairs(entries) do
    local old, prior = inherited[entry.key], entries[index - 1]
    if old and preceding[old] ~= (prior and (inherited[prior.key] or prior.key) or false) then return {} end
  end
  return inherited
end

local function store_state(s, previous, snapshot, tab, page_url, title)
  local entries = entries_of(snapshot.rows, features().document_order == true, page_url)
  local same = previous and previous.document == snapshot.document
  local next_ref = s.drive_refs or 0
  local inherited = same and rerendered(previous, entries) or {}
  local by_node, by_ref, rows, unfillable_refs, locked, unfollowable, roles, unlocked = {}, {}, {}, {}, {}, {}, {}, {}
  local bytes, truncated = 256, false
  for _, entry in ipairs(entries) do
    local ref
    if entry.actionable then
      ref = same and (previous.by_node[entry.key] or inherited[entry.key] and previous.by_node[inherited[entry.key]]) or nil
      if not ref then next_ref = next_ref + 1; ref = next_ref end
    end
    local line = ref and ("[e" .. ref .. "] " .. entry.line) or entry.line
    local size = #line + 64 + (ref and 32 or 0)
    for _, option in ipairs(entry.options or {}) do size = size + #option + 16 end
    if bytes + size > STATE_LIMIT then truncated = true; break end
    bytes = bytes + size
    if ref then
      by_node[entry.key], by_ref[ref] = ref, entry.key
      unfillable_refs[ref], locked[ref], unfollowable[ref] = entry.unfillable or nil, entry.locked, entry.unfollowable
      roles[ref], unlocked[ref] = entry.role, entry.unlocked
    end
    rows[#rows + 1] = { key = entry.key, ref = ref, line = line, plain = entry.plain, options = entry.options, role = entry.role,
      short = entry.short and (ref and ("[e" .. ref .. "] " .. entry.short) or entry.short) }
  end
  state_serial = state_serial + 1
  s.drive_refs = next_ref
  local state = { tab = tab, browser = snapshot.browser, document = snapshot.document, rows = rows, by_node = by_node, by_ref = by_ref,
    unfillable = unfillable_refs, locked = locked, unfollowable = unfollowable, roles = roles, unlocked = unlocked,
    truncated = truncated, total = #entries, url = page_url, title = title, serial = state_serial, inherited = inherited, known = {} }
  for _, row in ipairs(rows) do state.known[row.key] = true end
  local old = compact_item(s, tab)
  if old then s:remove(old) end
  s:store("compact", state, false, bytes)
  return state
end

local function output_cap()
  local ok, straps = pcall(require, "straps")
  local configured = ok and type(straps) == "table" and type(straps.config) == "table" and straps.config.max_tool_result_bytes
  if type(configured) == "number" then return math.max(1024, math.min(32768, configured - 1024)) end
  return 32768
end

local function tab_rows(s)
  local ok, listed = pcall(s.client.inspect, s.client, { kind = "tabs" })
  if not ok or type(listed) ~= "table" or type(listed.tabs) ~= "table" then return {} end
  return listed.tabs
end

local function tab_row(s, tab)
  for _, row in ipairs(tab_rows(s)) do if row.tab == tab then return row end end
end

local function resolve_tab(s, token, required)
  if token then
    local ok, raw = pcall(s.resolve, s, token, "tab")
    if not ok then error("straps-buff: tab token expired; omit tab to use the current tab or call buff_goto", 0) end
    return raw
  end
  if s.current_tab and tab_row(s, s.current_tab) then return s.current_tab end
  s.current_tab = nil
  local rows = tab_rows(s)
  if #rows == 1 then return rows[1].tab end
  if required then error("straps-buff: no current tab; call buff_goto or pass tab", 0) end
end

local function tab_token(s, tab)
  local token = s:store("tab", tab, true)
  s:touch(token)
  return token
end

local function header(kind, s, tab, info, brief)
  local token = tab_token(s, tab)
  if brief then return ("[untrusted %s] tab=%s"):format(kind, token) end
  return ("[untrusted %s] tab=%s url=%s title=%s"):format(kind, token, quote(info.url or "", URL_BYTES),
    quote(info.title or "", NAME_BYTES))
end

local function error_text(record)
  local err = record.error
  return type(err) == "table" and (err.message or err.code) or err
end

local function raw_error(record) return tostring(error_text(record) or "") end

local function code_of(record) return type(record.error) == "table" and record.error.code or nil end

local function starts_with(text, prefix) return text:sub(1, #prefix) == prefix end

local function without_stack(text)
  return (tostring(text):gsub("\n%s+at .*$", ""):gsub("^node action failed: Error: ", ""))
end

local function message(record)
  if record.outcome == "succeeded" and record.value == nil then return quote("result dropped by Buff retention limits") end
  local text = quote(without_stack(error_text(record) or record.outcome or "no outcome"), 512)
  if code_of(record) == "javascript_exception" then return "page script threw " .. text end
  return text
end

local function failure(label, record, token, suffix)
  local line = ("failed %s: %s%s"):format(label, message(record), suffix or "")
  local effectful = label ~= "wait" and label ~= "read" and label ~= "snapshot"
  local uncertain = effectful and (record.outcome == "unknown" or record.outcome == "unresolved" or record.state == "observer_detached")
  if uncertain then line = line .. " outcome=" .. tostring(record.outcome) .. "; do not retry" end
  if code_of(record) == "uncertain_browser" then line = line .. "; call buff_goto for recovery steps" end
  if token and uncertain then
    line = line .. " (operation " .. token .. "; inspect with buff_inspect kind=operation)"
  end
  return line
end

local function dispatch(s, request, ctx, options)
  return require("straps-buff.tools").dispatch(s, request, ctx, options)
end

local function too_large(snapshot)
  local bytes = snapshot and snapshot.bytes or "unknown"
  local limit = snapshot and snapshot.limit or "unknown"
  local advice = features().read_text == true and "; use buff_read" or "; use buff_evaluate"
  return ("page too large to snapshot (%s bytes > %s)%s"):format(tostring(bytes), tostring(limit), advice)
end

local function closed_tab_advice(s, tab, closed)
  local ok, status = pcall(s.client.inspect, s.client, { kind = "status" })
  if not ok or type(status) ~= "table" or status.state ~= "running" then return "" end
  local open = {}
  for _, row in ipairs(tab_rows(s)) do
    if row.tab == tab and not closed then return "" end
    if row.tab ~= tab and #open < OPEN_TAB_ADVICE then
      local stored, token = pcall(tab_token, s, row.tab)
      if not stored then return "; the tab closed; list tabs with buff_inspect kind=tabs" end
      open[#open + 1] = "tab=" .. token
    end
  end
  if #open == 0 then return "; the tab closed and no tab is open; call buff_goto new_tab=true" end
  return "; the tab closed; pass one of " .. table.concat(open, " ") .. ", or list tabs with buff_inspect kind=tabs"
end

local function tab_failure(s, tab, label, record, token, suffix)
  local closed = code_of(record) == "tab_closed" or starts_with(raw_error(record), "tab closed during ")
  return failure(label, record, token, suffix) .. closed_tab_advice(s, tab, closed)
end

local function capture(s, tab, ctx)
  local record
  for _ = 1, 2 do
    record = dispatch(s, { action = "snapshot", target = { tab = tab } }, ctx, { track = false })
    local reason = raw_error(record)
    if record.outcome == "succeeded" or not reason:find("document changed during snapshot", 1, true) then break end
  end
  if record.outcome ~= "succeeded" then return nil, tab_failure(s, tab, "snapshot", record) end
  local snapshot = record.value
  if record.retention and record.retention.truncated then return nil, too_large(record.retention) end
  if type(snapshot) == "table" and snapshot.truncated then return nil, too_large(snapshot) end
  if type(snapshot) ~= "table" or type(snapshot.rows) ~= "table" then
    return nil, "snapshot failed: Buff returned no page data; call buff_page"
  end
  local info = tab_row(s, tab) or {}
  local _, previous = compact_item(s, tab)
  return store_state(s, previous, snapshot, tab, info.url, info.title), nil, previous
end

local function shown(row, input)
  local find = input.find and input.find:lower()
  if input.interactive and not row.ref then return nil end
  if not find then return row.line end
  local matching = {}
  for _, option in ipairs(row.options or {}) do
    local quoted = quote(option, NAME_BYTES)
    if #matching < OPTIONS and quoted:lower():find(find, 1, true) then matching[#matching + 1] = quoted end
  end
  if #matching > 0 then return (row.short or row.line) .. " matching=[" .. table.concat(matching, ",") .. "]" end
  if row.line:lower():find(find, 1, true) then return row.line end
end

local function select_lines(state, input)
  local lines = {}
  for _, row in ipairs(state.rows) do lines[#lines + 1] = shown(row, input) end
  return lines
end

local function used(lines)
  return #lines == 0 and 0 or #table.concat(lines, "\n") + 1
end

local function fit(line, room)
  if #line <= room then return line end
  local last, index = boundary(line, math.max(0, room - 12)), 1
  while true do
    local start = line:find("\\", index, true)
    if not start or start > last then break end
    local stop = start + 1
    if line:sub(start + 1, start + 2) == "u{" then stop = line:find("}", start, true) or #line
    elseif line:sub(start + 1, start + 1) == "u" then stop = start + 5 end
    if stop > last then last = start - 1; break end
    index = stop + 1
  end
  return line:sub(1, last) .. " …[cut]"
end

local function page_text(retained, offset, limit, reserve)
  local cap = math.max(1024, output_cap() - (reserve or 0))
  local out, bytes, last = {}, #retained.header + 128, offset - 1
  for index = offset, math.min(#retained.lines, offset + limit - 1) do
    local line = retained.lines[index]
    if bytes + #line + 1 > cap then
      if #out > 0 then break end
      line = fit(line, cap - bytes - 1)
    end
    out[#out + 1] = line
    bytes = bytes + #line + 1
    last = index
  end
  local first = retained.header .. (" rows=%d-%d/%d"):format(#out > 0 and offset or 0, #out > 0 and last or 0, #retained.lines)
    .. (retained.filtered and " filtered" or "")
  if retained.truncated then first = first .. (" truncated kept=%d of %d"):format(retained.kept, retained.total) end
  table.insert(out, 1, first)
  if last < #retained.lines then out[#out + 1] = "next: buff_page offset=" .. (last + 1) end
  return table.concat(out, "\n")
end

local function show_page(s, state, input, reserve)
  local retained = { tab = state.tab, serial = state.serial, lines = select_lines(state, input),
    header = header("page", s, state.tab, state), truncated = state.truncated, kept = #state.rows, total = state.total,
    filtered = (input.find or input.interactive) and true or nil }
  local bytes = #retained.header + 256
  for _, line in ipairs(retained.lines) do bytes = bytes + #line + 16 end
  s:store("page_lines", retained, false, math.min(bytes, limits.snapshot))
  local text = page_text(retained, 1, input.limit or PAGE_LIMIT, reserve)
  if #retained.lines == 0 and (input.find or input.interactive) then text = text .. "\nno line matches find or interactive" end
  return text
end

local function bytes_of(lines, first, limit)
  local total = #first
  for index = 1, math.min(#lines, limit) do total = total + #lines[index] + 1 end
  return total
end

local function show_diff(s, previous, state, input, reserve)
  if not previous or previous.document ~= state.document then
    local reason = "navigated\n"
    return reason .. show_page(s, state, input, reserve + #reason)
  end
  local before, after, changes, changed_keys = {}, {}, {}, {}
  local options_of, position, order = {}, {}, {}
  for index, row in ipairs(previous.rows) do
    before[row.key], position[row.key] = row.line, index
    if row.short then options_of[row.key] = row.line:sub(#row.short + 1) end
  end
  for _, row in ipairs(state.rows) do
    local key = state.inherited[row.key] or row.key
    after[key] = true
    if position[key] then order[#order + 1] = key end
    if before[key] ~= row.line then changed_keys[key] = true end
    local line = shown(row, input)
    if line and before[key] == nil then
      if not previous.truncated then changes[#changes + 1] = "+ " .. line end
    elseif line and before[key] ~= row.line then
      local same_options = row.short and line == row.line and options_of[key] == row.line:sub(#row.short + 1)
      changes[#changes + 1] = "~ " .. (same_options and row.short or line)
    end
  end
  if not state.truncated then
    for _, row in ipairs(previous.rows) do
      if not after[row.key] then changed_keys[row.key] = true end
      local line = not after[row.key] and shown(row, input)
      if line then changes[#changes + 1] = "- " .. line end
    end
  end
  local reordered, last = false, 0
  for _, key in ipairs(order) do
    reordered = reordered or position[key] < last
    last = position[key]
  end
  local brief = previous.url == state.url and previous.title == state.title
  local full = header("page", s, state.tab, state)
  local out = { brief and header("page", s, state.tab, state, true) or full }
  local page_lines, page_limit, limit = select_lines(state, input), input.limit or PAGE_LIMIT, input.limit or DIFF_LIMIT
  local shorter = #page_lines <= page_limit and bytes_of(changes, out[1], limit) > bytes_of(page_lines, full, page_limit)
  if not (previous.truncated or state.truncated) and (reordered or shorter) then
    if reordered then for _, key in ipairs(order) do changed_keys[key] = true end end
    local reason = (reordered and "rows reordered" or "most rows changed") .. "; the page follows\n"
    return reason .. show_page(s, state, input, reserve + #reason), changed_keys
  end
  if previous.truncated or state.truncated then
    local omitted = previous.truncated and state.truncated and "added and removed" or previous.truncated and "added" or "removed"
    out[#out + 1] = "partial diff: page exceeds the compact limit, so " .. omitted .. " rows are omitted; use buff_page find="
  end
  if #changes == 0 then
    local filtered = next(changed_keys) and (input.find or input.interactive)
    out[#out + 1] = filtered and "no line matches find or interactive" or "no visible change"
  end
  local cap, bytes = math.max(1024, output_cap() - reserve), #table.concat(out, "\n")
  for index, line in ipairs(changes) do
    if index == 1 then line = fit(line, cap - 128 - bytes - 1) end
    if index > limit or bytes + #line + 1 > cap - 128 then
      out[#out + 1] = ("%d more changes; call buff_page"):format(#changes - index + 1)
      break
    end
    out[#out + 1] = line
    bytes = bytes + #line + 1
  end
  return table.concat(out, "\n"), changed_keys
end

local function wait_request(tab, wait, settle)
  wait = wait or {}
  return { action = "wait", target = { tab = tab }, text = wait.text, gone = wait.gone, url = wait.url,
    timeout = wait.timeout or 5000, settle = wait.settle or settle or 0 }
end

local function run_wait(s, tab, wait, settle, ctx, lines)
  if features().wait ~= true then
    lines[#lines + 1] = wait and "wait unsupported: this Buff lacks features.wait"
      or "note: result may predate a navigation started by this action; call buff_page"
    return
  end
  local record = dispatch(s, wait_request(tab, wait, settle), ctx, { track = false })
  if record.outcome ~= "succeeded" then
    local more = code_of(record) == "wait_timeout" and "; pass a longer wait.timeout or another wait condition, or act on the current page"
    lines[#lines + 1] = tab_failure(s, tab, "wait", record, nil, more)
    return true
  end
end

local function goto_page(s, input, ctx)
  if input.tab and input.new_tab then error("straps-buff: pass tab or new_tab, not both", 0) end
  if url_scheme(input.url) == "javascript" then error("straps-buff: javascript: URLs are refused; use buff_evaluate", 0) end
  local status = s.client:inspect({ kind = "status" }) or {}
  if status.uncertainty then
    local target = status.browser and (" target.browser=" .. s:store("browser", status.browser, true)) or ""
    return ("browser outcome uncertain: %s; stop it with buff_operate action=stop%s, await completion, then call buff_goto")
      :format(message({ error = status.uncertainty }), target)
  end
  if status.state == "starting" or status.state == "stopping" then return "browser is " .. status.state .. "; retry" end
  local lines = {}
  if status.state ~= "running" then
    local record, token = dispatch(s, { action = "start", options = input.headless ~= nil and { headless = input.headless } or nil }, ctx)
    if record.outcome ~= "succeeded" then return failure("start", record, token) end
    status = s.client:inspect({ kind = "status" }) or {}
  elseif input.headless ~= nil then
    lines[#lines + 1] = "note: headless ignored; browser already running"
  end
  local tab
  if input.tab then tab = resolve_tab(s, input.tab, true)
  elseif not input.new_tab then tab = resolve_tab(s, nil, false) end
  if not tab then
    local record, token = dispatch(s, { action = "new_tab", target = { browser = status.browser }, url = "about:blank" }, ctx)
    if record.outcome ~= "succeeded" or type(record.value) ~= "table" or not record.value.tab then
      return failure("new_tab", record, token)
    end
    tab = record.value.tab
  end
  s.current_tab = tab
  local url = (input.url:find("^%a[%w+.-]*://") or URL_SCHEMES[url_scheme(input.url) or ""]) and input.url or "https://" .. input.url
  local record, token = dispatch(s, { action = "navigate", target = { tab = tab }, url = url }, ctx)
  if record.outcome ~= "succeeded" then
    lines[#lines + 1] = tab_failure(s, tab, "goto " .. quote(url, URL_BYTES), record, token)
    return table.concat(lines, "\n")
  end
  local state, err = capture(s, tab, ctx)
  lines[#lines + 1] = state and show_page(s, state, input, used(lines)) or err
  if state and #state.rows == 0 then
    lines[#lines + 1] = "note: the page shows nothing yet; call buff_page with wait.settle, or wait.text for text you expect"
  end
  return table.concat(lines, "\n")
end

local function page(s, input, ctx)
  local tab = resolve_tab(s, input.tab, true)
  if input.offset then
    if input.find or input.interactive ~= nil or input.wait then
      error("straps-buff: offset continues the last page and cannot be combined with find, interactive or wait", 0)
    end
    local _, retained = retained_item(s, "page_lines", function() return true end)
    local _, state = compact_item(s, tab)
    if not retained or retained.tab ~= tab or not state or state.serial ~= retained.serial then
      error("straps-buff: retained page is for another tab or the page changed since; call buff_page without offset", 0)
    end
    if input.offset > math.max(1, #retained.lines) then
      error(("straps-buff: offset %d is past the end of the page (%d lines)"):format(input.offset, #retained.lines), 0)
    end
    s.current_tab = tab
    tab_token(s, tab)
    return page_text(retained, input.offset, input.limit or PAGE_LIMIT)
  end
  s.current_tab = tab
  local lines = {}
  if input.wait then run_wait(s, tab, input.wait, nil, ctx, lines) end
  if ctx.cancelled and ctx.cancelled() then return table.concat(lines, "\n") end
  local state, err = capture(s, tab, ctx)
  lines[#lines + 1] = state and show_page(s, state, input, used(lines)) or err
  return table.concat(lines, "\n")
end

local requests = {
  click = function() return { action = "activate" } end,
  follow = function() return { action = "follow" } end,
  submit = function() return { action = "submit" } end,
  check = function() return { action = "set_control", kind = "checkbox", value = true } end,
  uncheck = function() return { action = "set_control", kind = "checkbox", value = false } end,
  fill = function(step) return step.value and { action = "set_control", kind = "text", value = step.value } end,
  select = function(step) return step.value and { action = "set_control", kind = "select", value = step.value } end,
}

local CANNOT_FILL = "Buff cannot fill this control (number, date, rich-text, or custom input); set it with buff_evaluate"
local LOCKED = "; complete the step that enables it, or ask the user"
local function locked_text(kind) return "the page made this field " .. kind .. LOCKED end
local PAGE_CHANGED = "; call buff_page"
local edits = { fill = true, select = true, check = true, uncheck = true }
local refusals = {
  { "password fields cannot be filled", "; Buff does not fill password fields; ask the user to enter the value",
    { fill = true, select = true }, { control_refused = true } },
  { "control cannot be edited", function()
      return features().refusal_codes == true and "; the field is disabled or read-only" .. LOCKED
        or "; the field is disabled, read-only, or a password field" .. LOCKED
    end, edits, { control_refused = true, operation_failed = true } },
  { "unsupported text control", "; " .. CANNOT_FILL, { fill = true }, { control_refused = true } },
  { "ambiguous select value", "; several options share this label; read the option values with buff_evaluate, then select by value",
    { select = true }, { control_refused = true } },
  { "unsupported select value", function()
      return features().select_label == true
        and "; list the options with buff_page find=<part of the label>; select a label cut with … by its value, read with buff_evaluate"
        or "; this Buff matches option values only (labels need a newer Buff)"
    end, { select = true }, { control_refused = true } },
  { "unsupported checkbox", "; Buff checks only native checkboxes; use click", { check = true, uncheck = true },
    { control_refused = true } },
  { "unsupported control", function(action)
      return "; Buff cannot " .. action .. " this control; fill text boxes, select native selects, check native checkboxes, "
        .. "click other controls, or use buff_evaluate"
    end, nil, { operation_failed = true, control_refused = true } },
  { "submit button is disabled", LOCKED, { submit = true }, { submit_refused = true } },
  { "node has no form", "; click the page's search or submit button instead", { submit = true }, { submit_refused = true } },
  { "form validation failed", "; fill or correct the named field, then submit again", { submit = true }, { submit_refused = true } },
  { "follow refuses javascript", "; " .. SCRIPT_LINK, { follow = true }, { operation_failed = true } },
  { "follow refuses", "; use click", { follow = true }, { operation_failed = true } },
  { "document replaced", PAGE_CHANGED, nil, { operation_failed = true } },
  { "node expired or unknown", PAGE_CHANGED, nil, { operation_failed = true } },
  { "stale node identity", PAGE_CHANGED, nil, { operation_failed = true, control_refused = true, submit_refused = true } },
}

local function body_of(record)
  return (without_stack(raw_error(record)):gsub("^submit refused: ", ""))
end

local function advice(action, record)
  local code = code_of(record)
  local coded = features().refusal_codes == true
  local body = body_of(record)
  for _, refusal in ipairs(refusals) do
    local phrase, hint, allowed, codes = refusal[1], refusal[2], refusal[3], refusal[4]
    if (not coded or codes[code]) and starts_with(body, phrase) and (not allowed or allowed[action]) then
      return type(hint) == "function" and hint(action) or hint
    end
  end
end

local function other_tab_ref(s, number)
  local _, owner = retained_item(s, "compact", function(value) return number and value.by_ref[number] ~= nil end)
  local open = false
  for _, row in ipairs(owner and tab_rows(s) or {}) do open = open or row.tab == owner.tab end
  return open and ("e%d is from tab=%s; pass that tab"):format(number, tab_token(s, owner.tab)) or nil
end

local function ref_number(ref)
  return tonumber(ref:lower():match("^%[?e(%d+)%]?$") or "")
end

local fitting_roles = { fill = { textbox = true, searchbox = true, spinbutton = true, combobox = true },
  check = { checkbox = true }, uncheck = { checkbox = true }, select = { combobox = true, listbox = true } }

local function locked_advice(action, record, locked, role)
  local fits = fitting_roles[action] and fitting_roles[action][role]
  if features().refusal_codes == true or not (locked and fits) or not starts_with(body_of(record), "unsupported control") then
    return advice(action, record)
  end
  return "; " .. locked_text(locked)
end

local function step_label(step)
  return step.action .. " " .. (step.ref:match("^[%w%[%]]+$") and step.ref or quote(step.ref))
end

local function step_problem(s, state, step, number, request, before_first_success)
  if not (number and state.by_ref[number]) then
    return other_tab_ref(s, number) or "unknown ref; pass an [eN] ref from the latest page, or call buff_page"
  end
  if not request then return "value required" end
  if before_first_success and edits[step.action] and state.locked[number] then return locked_text(state.locked[number]) end
  if (step.action == "check" or step.action == "uncheck") and state.roles[number] == "radio" then
    return "Buff checks only native checkboxes; use click on the radio button"
  end
  if step.action == "fill" and state.unfillable[number] then return CANNOT_FILL end
  if step.action == "follow" and state.unfollowable[number] then return state.unfollowable[number] end
end

local function new_tab_notes(s, known, lines)
  local opened = {}
  for _, row in ipairs(tab_rows(s)) do if not known[row.tab] then opened[#opened + 1] = row end end
  for index, row in ipairs(opened) do
    if index > NEW_TAB_NOTES then
      lines[#lines + 1] = ("note: %d more new tabs opened; list them with buff_inspect kind=tabs"):format(#opened - NEW_TAB_NOTES)
      break
    end
    lines[#lines + 1] = ("note: new tab opened tab=%s url=%s; pass tab to use it"):format(tab_token(s, row.tab), quote(row.url, URL_BYTES))
  end
  return #opened
end

local function pass_abort(err)
  if type(err) ~= "string" or err:find("^straps: ") then error(err, 0) end
end

local function act(s, input, ctx)
  local tab = resolve_tab(s, input.tab, true)
  s.current_tab = tab
  local _, state = compact_item(s, tab)
  local steps = input.steps or { { ref = input.ref, action = input.action, value = input.value } }
  if not state then
    local elsewhere = other_tab_ref(s, ref_number(steps[1].ref))
    if elsewhere then return "failed " .. step_label(steps[1]) .. ": " .. elsewhere end
    error("straps-buff: refs expired or unknown for this tab; call buff_page", 0)
  end
  if features().submit ~= true then
    for _, step in ipairs(steps) do
      if step.action == "submit" then return "failed " .. step_label(step) .. ": this Buff lacks features.submit; no step ran" end
    end
  end
  local lines, succeeded, settle, stopped, clicked, edited, replaced = {}, 0, nil, false, nil, {}, nil
  local function cancelled() return ctx.cancelled and ctx.cancelled() end
  local known = {}
  for _, row in ipairs(tab_rows(s)) do known[row.tab] = true end
  for index, step in ipairs(steps) do
    local label = step_label(step)
    if cancelled() then lines[#lines + 1] = "cancelled before step " .. index; break end
    local number = ref_number(step.ref)
    local request = requests[step.action](step)
    local problem = step_problem(s, state, step, number, request, succeeded == 0)
    local record, token
    if not problem then
      if step.action == "select" and features().select_match == true then request.match = "label" end
      request.target = { browser = state.browser, tab = tab, document = state.document, node = state.by_ref[number] }
      local dispatched
      dispatched, record, token = pcall(dispatch, s, request, ctx)
      if not dispatched then
        pass_abort(record)
        problem = quote(record, 512)
      end
    end
    if problem then
      lines[#lines + 1] = "failed " .. label .. ": " .. problem
      stopped = true
      break
    end
    if record.outcome ~= "succeeded" then
      local hint = locked_advice(step.action, record, state.locked[number], state.roles[number])
      lines[#lines + 1] = tab_failure(s, tab, label, record, token, hint)
      local thrown = code_of(record) == "javascript_exception"
      if not thrown and starts_with(raw_error(record), "node expired or unknown") then replaced = number end
      stopped = true
      break
    end
    lines[#lines + 1] = "ok " .. label
    succeeded = succeeded + 1
    if step.action == "click" or step.action == "submit" then settle = 250 end
    if edits[step.action] then edited[state.by_ref[number]] = true end
    clicked = step.action == "click" and number or nil
  end
  if succeeded == 0 or cancelled() then return table.concat(lines, "\n") end
  local ok, err = pcall(function()
    local wait = not stopped and input.wait or nil
    local wait_failed = (wait or settle) and run_wait(s, tab, wait, settle, ctx, lines)
    local opened = settle and new_tab_notes(s, known, lines) or 0
    if input.result == "none" or cancelled() then return end
    local current, problem, previous = capture(s, tab, ctx)
    if not current then lines[#lines + 1] = problem; return end
    local reserve = used(lines)
    if input.result == "page" then lines[#lines + 1] = show_page(s, current, input, reserve); return end
    local text, changed_keys = show_diff(s, previous, current, input, reserve + NOTE_BYTES)
    lines[#lines + 1] = text
    if replaced and current.by_ref[replaced] and current.by_ref[replaced] ~= state.by_ref[replaced] then
      lines[#lines + 1] = ("note: e%d now names the element that replaced it; retry the step"):format(replaced)
    end
    local outside = changed_keys == nil
    local enabled_key = next(edited) and clicked and state.locked[clicked] == "disabled" and not current.locked[clicked]
      and state.unlocked[clicked] == current.unlocked[clicked] and state.by_ref[clicked]
    for key in pairs(changed_keys or {}) do if not edited[key] and key ~= enabled_key then outside = true end end
    local button = opened == 0 and clicked and not stopped and not wait_failed and current.roles[clicked] == "button"
    if button and state.locked[clicked] and current.locked[clicked] then
      lines[#lines + 1] = "note: the button is " .. current.locked[clicked] .. (next(edited)
        and "; if an earlier step enables it after a delay, call buff_page with wait.settle, then click again; else" .. LOCKED:sub(2)
        or LOCKED)
    elseif button and not outside then
      lines[#lines + 1] = "note: the click changed nothing" .. (next(edited) and " outside the edited fields" or "")
        .. "; if this button submits a form, use action=submit to see why the form did not submit; if it loads content later, "
        .. "call buff_page with wait"
    end
  end)
  if not ok then
    pass_abort(err)
    lines[#lines + 1] = "snapshot failed: " .. quote(err, 512)
  end
  return table.concat(lines, "\n")
end

local function read(s, input, ctx)
  local tab = resolve_tab(s, input.tab, true)
  if features().read_text ~= true then error("straps-buff: buff_read requires Buff features.read_text", 0) end
  local scope = input.scope or "main"
  local offset, retained = input.offset or 1, nil
  s.current_tab = tab
  if offset > 1 then
    retained = select(2, retained_item(s, "text", function(value) return value.tab == tab and value.scope == scope end))
    local current = tab_row(s, tab)
    if not retained or (current and tostring(current.url or "") ~= retained.listed_url) then
      error("straps-buff: retained text expired, is for another tab, or the tab's URL changed; call buff_read without offset", 0)
    end
  end
  if not retained then
    local record = dispatch(s, { action = "read_text", target = { tab = tab }, scope = scope }, ctx, { track = false })
    if record.outcome ~= "succeeded" or type(record.value) ~= "table" then return tab_failure(s, tab, "read", record) end
    local value = record.value
    retained = { tab = tab, scope = scope, url = value.url, title = value.title, text = clean(value.text, false),
      truncated = value.truncated == true, listed_url = tostring((tab_row(s, tab) or {}).url or "") }
    s:store("text", retained, false, #retained.text + 512)
  end
  local text = retained.text
  if offset > 1 and offset > #text then
    error(("straps-buff: offset %d is past the end of the text (%d bytes)"):format(offset, #text), 0)
  end
  local byte = text:byte(offset)
  if byte and byte >= 0x80 and byte < 0xc0 then error("straps-buff: offset splits a UTF-8 character", 0) end
  local top = header("text", s, tab, retained)
  local cap, limit = output_cap() - #top - 128, input.limit or READ_LIMIT
  local chunk, body
  repeat
    local last = boundary(text, math.min(#text, offset + limit - 1))
    if last < offset and offset <= #text then error("straps-buff: limit is smaller than one UTF-8 character", 0) end
    chunk = text:sub(offset, last)
    body = quote(chunk)
    limit = math.floor(limit / 2)
  until #body <= cap or limit < 4
  local last = offset + #chunk - 1
  local first = top .. (" bytes=%d-%d/%d"):format(#chunk > 0 and offset or 0, last, #text)
  if retained.truncated then first = first .. " truncated_at_source" end
  local out = { first, body }
  if last < #text then out[#out + 1] = "next: buff_read offset=" .. (last + 1) end
  return table.concat(out, "\n")
end

local handlers = { buff_goto = goto_page, buff_page = page, buff_act = act, buff_read = read }

function M.call(name, input, ctx)
  local s = session.get(ctx.bufnr, require("buff.api"))
  session.sweep()
  if s.client.generation then session.generation(s.client:generation()) end
  return handlers[name](s, input, ctx)
end

return M
