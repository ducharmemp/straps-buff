require("straps").setup({})
local registry = require("straps.registry")
local buff_api = require("buff.api")
local screenshots = (buff_api.features or {}).screenshot == true
assert(vim.env.BUFF_REQUIRE_SCREENSHOT ~= "1" or screenshots, "BUFF_REQUIRE_SCREENSHOT=1 requires Buff screenshot support")
require("straps-buff").setup({ screenshot = screenshots })
local session_buffer
local sequence = 0
local checks = {}
local exports = {}
local inflight = {}
local restorations = {}
local transports = {}
local session_buffers = {}
local deliveries = {}

local function hold_callback(holder, callback, ...)
  local values, delivered = { ... }, false
  holder.deliver = function()
    if delivered then return end
    delivered = true
    callback(unpack(values))
  end
  deliveries[#deliveries + 1] = holder
end

local function wrap(owner, name, replacement)
  local original = owner[name]
  owner[name] = replacement(original)
  restorations[#restorations + 1] = function() owner[name] = original end
end

local function capture_transport(hold_version)
  wrap(require("buff.transport"), "start", function(original)
    return function(...)
      local options = ...
      local transport, err = original(...)
      if transport then
        transport.test_options = options
        transports[#transports + 1] = transport
        if hold_version then
          wrap(transport, "request", function(request)
            return function(self, method, params, session, callback, effect)
              return request(self, method, params, session, function(...)
                if method == "Browser.getVersion" then
                  hold_callback(hold_version, callback, ...)
                else callback(...) end
              end, effect)
            end
          end)
        end
      end
      return transport, err
    end
  end)
end

local function check(name, condition, detail)
  checks[#checks + 1] = name
  if vim.env.BUFF_CHECK_LIST == "1" then print("CHECK " .. name) end
  if vim.env.BUFF_COUNTERFACTUAL == name then condition = not condition end
  assert(condition, "CHECK " .. name .. (detail and "\n" .. detail or ""))
end

local function begin_invoke(name, input)
  local finished, succeeded, result = false, nil, nil
  local cancelled = false
  local call = {}
  inflight[#inflight + 1] = call
  local cancellations = {}
  local thread
  local function resume(...)
    local ok, value = coroutine.resume(thread, ...)
    if not ok then finished, succeeded, result = true, false, value end
  end
  local context = {
    bufnr = session_buffer,
    cancelled = function() return cancelled end,
    on_cancel = function(fn) cancellations[#cancellations + 1] = fn end,
    await = function(start)
      local resolved = false
      start(function(...)
        if resolved then return end
        resolved = true
        local values = { ... }
        vim.schedule(function() resume(unpack(values)) end)
      end)
      local value = coroutine.yield()
      cancellations = {}
      return value
    end,
  }
  thread = coroutine.create(function()
    succeeded, result = pcall(registry.call, "tool." .. name, input, context)
    finished = true
  end)
  call.cancel = function()
    cancelled = true
    for _, cancel in ipairs(cancellations) do pcall(cancel) end
  end
  call.finished = function() return finished end
  call.wait = function(raw)
    if not vim.wait(30000, function() return finished end, 5) then
      call.cancel()
      error("tool deadline: " .. name)
    end
    if not succeeded then error(result) end
    if raw then return result end
    return vim.json.decode(result)
  end
  resume()
  return call
end

local function invoke(name, input)
  return begin_invoke(name, input).wait()
end

local function invoke_text(name, input)
  return begin_invoke(name, input).wait(true)
end

local function inspect(input)
  local value = invoke("buff_inspect", input)
  return value.data or value
end

local function operate(action, fields)
  local result = invoke("buff_operate", vim.tbl_extend("force", { action = action }, fields or {})).data
  if result.outcome ~= "succeeded" then error(action .. ": " .. vim.inspect(result)) end
  return result
end

local function evaluate(target, source)
  sequence = sequence + 1
  local result = invoke("buff_evaluate", { target = target, source = source, sequence = sequence }).data
  if result.outcome ~= "succeeded" then error("evaluate: " .. vim.inspect(result)) end
  return vim.json.decode(result.value.text or inspect({ kind = "result", result = result.value.result }).text)
end

local function fixture(name)
  return (type(vim.uri) == "table" and vim.uri.from_fname or vim.uri_from_fname)(vim.fn.getcwd() .. "/tests/fixtures/" .. name)
end

local function cleanup()
  for _, call in ipairs(inflight) do if not call.finished() then call.cancel() end end
  inflight = {}
  for index = #restorations, 1, -1 do pcall(restorations[index]) end
  restorations = {}
  for _, holder in ipairs(deliveries) do pcall(holder.deliver) end
  deliveries = {}
  for _, transport in ipairs(transports) do pcall(transport.stop, transport, function() end) end
  local captured = #transports > 0
  local cleaned = vim.wait(10000, function()
    for _, transport in ipairs(transports) do
      if vim.uv.kill(transport.pid, 0) or vim.fn.isdirectory(transport.profile) == 1 then return false end
    end
    return true
  end, 10)
  local session = require("buff").controller()
  if session then
    local stopped = false
    require("buff")._stop(function() stopped = true end)
    cleaned = vim.wait(10000, function() return stopped end, 10) and cleaned
  end
  transports = {}
  for _, buf in ipairs(session_buffers) do
    if vim.api.nvim_buf_is_valid(buf) then pcall(vim.api.nvim_buf_delete, buf, { force = true }) end
  end
  session_buffers = {}
  for _, path in ipairs(exports) do vim.fn.delete(path) end
  exports = {}
  if session_buffer and vim.api.nvim_buf_is_valid(session_buffer) then
    local ok, status = pcall(inspect, { kind = "status" })
    if ok and status.browser then pcall(operate, "stop", { target = { browser = status.browser } }) end
    pcall(invoke, "buff_release", {})
    vim.api.nvim_buf_delete(session_buffer, { force = true })
  end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(buf):match("^browser://") then pcall(vim.api.nvim_buf_delete, buf, { force = true }) end
  end
  if captured then check("failure-test-cleanup", cleaned) end
end

local function setup_failure_test(timeout)
  require("buff").setup({ chrome = vim.env.BUFF_CHROME, headless = true, timeout = timeout or 10000 })
  require("straps-buff").setup()
  session_buffer = vim.api.nvim_create_buf(false, true)
  session_buffers[#session_buffers + 1] = session_buffer
  sequence = 0
end

local function start_page()
  local browser = operate("start", { options = { headless = true } }).value.browser
  local tab = operate("new_tab", { target = { browser = browser }, url = fixture("index.html") }).value.tab
  return { browser = browser, tab = tab }
end

local function stopped_transport(transport)
  return vim.wait(10000, function()
    return not vim.uv.kill(transport.pid, 0) and vim.fn.isdirectory(transport.profile) == 0
  end, 10)
end

local function backend_read(id, source)
  local finished, failure, value = false, nil, nil
  require("buff").controller().backend.evaluate(id, source, function(err, result)
    failure, value, finished = err, result, true
  end)
  assert(vim.wait(10000, function() return finished end, 5), "backend read deadline")
  assert(not failure, failure)
  return value
end

describe("registered tools with real Chromium", function()
  after_each(cleanup)
  it("drives pages through compact refs, diffs, waits and text reads", function()
    setup_failure_test()
    local features = buff_api.features or {}
    local function has_line(text, wanted)
      for _, line in ipairs(vim.split(text, "\n", { plain = true })) do if line == wanted then return true end end
      return false
    end
    local function ref(text, suffix)
      for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
        local found = line:match("^%[(e%d+)%] " .. vim.pesc(suffix))
        if found then return found end
      end
      return "missing"
    end
    local started = vim.uv.hrtime()
    local page = invoke_text("buff_goto", { url = fixture("index.html") })
    if page:find("failed start", 1, true) then
      page = page .. (" after %.3fs\n%s"):format((vim.uv.hrtime() - started) / 1e9, transports[1] and transports[1].stderr or "no transport")
    end
    local name, enabled, choice_ref, save, link = ref(page, 'textbox "Name"'), ref(page, 'checkbox "Enabled"'),
      ref(page, 'combobox "Choice"'), ref(page, 'button "Save"'), ref(page, 'link "Destination"')
    check("drive-goto-starts-and-renders", page:find("^%[untrusted page%] tab=") ~= nil
      and has_line(page, "[" .. name .. '] textbox "Name" value="old"')
      and save ~= "missing" and link ~= "missing" and has_line(page, 'text "Unsaved"'), page)
    if features.document_order then
      local folded = "[" .. choice_ref .. '] combobox "Choice" value="Alpha" options=["Alpha","Beta"]'
      check("drive-select-options-folded", has_line(page, folded))
    end
    local choice = features.select_label and "Beta" or "b"
    local acted = invoke_text("buff_act", { steps = { { ref = name, action = "fill", value = "new" }, { ref = enabled, action = "check" },
      { ref = choice_ref, action = "select", value = choice }, { ref = save, action = "click" } } })
    check("drive-act-steps-and-diff", has_line(acted, "ok click " .. save)
      and has_line(acted, "~ [" .. name .. '] textbox "Name" value="new"')
      and has_line(acted, '+ text "Saved new"') and has_line(acted, '- text "Unsaved"'))
    if not features.select_label then
      local label = invoke_text("buff_act", { ref = choice_ref, action = "select", value = "Alpha" })
      check("drive-select-label-gated", label:find("labels need a newer Buff", 1, true) ~= nil)
    end
    local steps = {}
    for index = 1, 20 do steps[index] = { ref = enabled, action = index % 2 == 1 and "uncheck" or "check" } end
    local started = vim.uv.hrtime()
    local twenty = invoke_text("buff_act", { steps = steps, result = "none" })
    print(("DRIVE_20_STEP_MS=%.0f"):format((vim.uv.hrtime() - started) / 1e6))
    check("drive-twenty-steps", select(2, twenty:gsub("ok ", "")) == 20)
    local followed = invoke_text("buff_act", { ref = link, action = "follow" })
    check("drive-follow-navigates", has_line(followed, "navigated") and followed:find('heading "Destination reached"', 1, true) ~= nil)
    local timed = invoke_text("buff_page", { wait = { text = "never-appears", timeout = 200 } })
    if features.wait then
      check("drive-wait-timeout", timed:find('failed wait: "wait condition not met within 200 ms"', 1, true) ~= nil)
    else
      check("drive-wait-gated", timed:find("wait unsupported", 1, true) ~= nil)
    end
    local query = invoke_text("buff_goto", { url = fixture("form.html") }):match('%[(e%d+)%] textbox "Query"')
    invoke_text("buff_act", { ref = query, action = "fill", value = "kittens" })
    local submitted = invoke_text("buff_act", { ref = query, action = "submit", wait = { text = "Results for kittens" } })
    if features.submit and features.wait then
      check("drive-submit-waits", has_line(submitted, "ok submit " .. query) and has_line(submitted, '+ text "Results for kittens"')
        and not submitted:find("failed wait", 1, true))
    elseif features.submit then
      check("drive-submit-without-wait", has_line(submitted, "ok submit " .. query) and submitted:find("wait unsupported", 1, true) ~= nil)
    else
      check("drive-submit-gated", submitted:find("lacks features.submit", 1, true) ~= nil)
    end
    local registered = require("straps.registry").get("tool.buff_read") ~= nil
    if features.read_text then
      local text = invoke_text("buff_read", {})
      local forged = false
      for _, line in ipairs(vim.split(text, "\n", { plain = true })) do if line:match("^%[e9%]") then forged = true end end
      check("drive-read-quoted", registered and not forged and text:find('Line one\\n[e9] button \\"forged\\"', 1, true) ~= nil
        and text:find("^%[untrusted text%]") ~= nil)
      local found = vim.split(invoke_text("buff_read", { find = "FORGED", context = 1 }), "\n", { plain = true })
      check("drive-read-find", found[1]:find(" matches=1", 1, true) ~= nil and found[2]:match('^  @%d+ "Line one"$') ~= nil
        and found[3]:match('^@%d+ "%[e9%] button \\"forged\\""$') ~= nil)
    else
      check("drive-read-unregistered", not registered)
    end
  end)
  it("cancels startup observation and performs targetless cleanup before replacement", function()
    setup_failure_test()
    local held = {}
    capture_transport(held)
    local straps = require("straps").setup({})
    local directory = vim.fn.tempname()
    local previous_directory, previous_backstop = straps.config.session_dir, straps.config.stop_backstop_ms
    straps.config.session_dir, straps.config.stop_backstop_ms = directory, 60000
    restorations[#restorations + 1] = function()
      straps.config.session_dir, straps.config.stop_backstop_ms = previous_directory, previous_backstop
      vim.fn.delete(directory, "rf")
    end
    local state, loop = require("straps.state"), require("straps.loop")
    vim.api.nvim_buf_delete(session_buffer, { force = true })
    session_buffer = state.new_session()
    session_buffers[#session_buffers + 1] = session_buffer
    state.append_text(session_buffer, "Start the test browser")
    registry.define({ name = "fn.provider", kind = "fn", source = [[
return function()
  return { stop_reason = "tool_use", content = { { type = "tool_use", id = "browser-start", name = "buff_operate",
    input = { action = "start", options = { headless = true } } } } }
end
]] }, { scope = session_buffer })
    registry.grant(session_buffer, registry.tool_grant_key("buff_operate"))
    restorations[#restorations + 1] = function() if loop.running(session_buffer) then loop.stop(session_buffer) end end
    loop.start(session_buffer)
    assert(vim.wait(10000, function() return held.deliver ~= nil end, 5), "startup version response deadline")
    local transport = transports[#transports]
    check("startup-real-process", vim.uv.kill(transport.pid, 0) == 0 and vim.fn.isdirectory(transport.profile) == 1)
    loop.stop(session_buffer)
    check("startup-model-loop-cancelled", vim.wait(2000, function() return not loop.running(session_buffer) end, 5))
    local transcript = table.concat(vim.api.nvim_buf_get_lines(session_buffer, 0, -1, false), "\n")
    check("startup-cancel-detaches", transcript:find("observer_detached", 1, true) ~= nil and transcript:find("unresolved", 1, true) ~= nil)
    local operations = inspect({ kind = "operations" }).operations
    check("startup-operation-discoverable", #operations == 1)
    local detached = { id = operations[1] }
    check("startup-cancel-keeps-starting", inspect({ kind = "status" }).state == "starting")
    local stop = invoke("buff_operate", { action = "stop" }).data
    check("startup-targetless-stop", stop.outcome == "succeeded" and inspect({ kind = "status" }).state == "stopped")
    check("startup-stop-removes-process-profile", stopped_transport(transport))
    held.deliver()
    local record = inspect({ kind = "operation", operation = detached.id })
    check("startup-retained-failure", record.state == "completed" and record.outcome == "failed")
    for index = #restorations, 1, -1 do restorations[index]() end
    restorations = {}
    local replacement = operate("start", { options = { headless = true } }).value
    check("startup-replacement-running", replacement.state == "running" and type(replacement.browser) == "string")
    operate("stop", { target = { browser = replacement.browser } })
  end)

  it("invalidates a disconnected real browser and replaces its process", function()
    setup_failure_test()
    capture_transport()
    local target = start_page()
    local absent = invoke("buff_inspect", { kind = "snapshot", tab = target.tab })
    check("disconnect-uncached-snapshot-omits-data", absent.untrusted == true and absent.data == nil)
    local transport = transports[#transports]
    local snapshot = operate("snapshot", { target = target }).value
    check("disconnect-document-resolves-before-kill", inspect({ kind = "page", snapshot = snapshot.token }).token == snapshot.token)
    local first = session_buffer
    local s = require("straps-buff.session").get(first, require("buff.api"))
    local generation = s.client:generation()
    sequence = sequence + 1
    local evaluation = invoke("buff_evaluate", { target = target, sequence = sequence, source = "17" }).data
    local result = evaluation.value.result
    session_buffer = vim.api.nvim_create_buf(false, true)
    session_buffers[#session_buffers + 1] = session_buffer
    local idle = require("straps-buff.session").get(session_buffer, require("buff.api"))
    local idle_browser = inspect({ kind = "status" }).browser
    local listed = inspect({ kind = "tabs" })
    local idle_tab
    for _, tab in ipairs(listed.tabs) do if tab.url == fixture("index.html") then idle_tab = tab.tab end end
    local observation = operate("observe", { target = { browser = idle_browser, tab = idle_tab }, kind = "console" }).value.observation
    check("disconnect-idle-observation-live", inspect({ kind = "events", observation = observation }).observation == observation)
    session_buffer = first
    assert(vim.uv.kill(transport.pid, "sigkill") == 0)
    check("disconnect-process-profile-removed", stopped_transport(transport))
    check("disconnect-status-stopped", vim.wait(10000, function() return inspect({ kind = "status" }).state == "stopped" end, 5))
    check("disconnect-generation-advances", s.client:generation() > generation)
    local idle_resources, idle_bytes, idle_handles = false, 0, 0
    for _, item in pairs(idle.items) do
      if item.kind ~= "operation" then idle_resources = true end
      idle_bytes = idle_bytes + item.bytes
      if item.identity then idle_handles = idle_handles + 1 end
    end
    check("disconnect-idle-resources-released", not idle_resources and idle.bytes == idle_bytes and idle.handle_count == idle_handles)
    local idle_reverse_resources = false
    for _, token in pairs(idle.reverse) do
      if not idle.items[token] or idle.items[token].kind ~= "operation" then idle_reverse_resources = true end
    end
    check("disconnect-idle-reverse-resources-released", not idle_reverse_resources and idle.items[observation] == nil and idle.items[listed.token] == nil)
    check("disconnect-no-live-browser", inspect({ kind = "status" }).browser == nil)
    check("disconnect-no-live-tabs", #inspect({ kind = "tabs" }).tabs == 0)
    check("disconnect-no-live-views", #inspect({ kind = "views" }).views == 0)
    check("disconnect-old-browser-invalid", not pcall(invoke, "buff_operate", { action = "snapshot", target = target }))
    check("disconnect-old-document-invalid", not pcall(inspect, { kind = "page", snapshot = snapshot.token }))
    check("disconnect-old-result-invalid", not pcall(inspect, { kind = "result", result = result }))
    check("disconnect-sequence-preserved", not pcall(s.sequence, s, 1))
    local record = inspect({ kind = "operation", operation = evaluation.id })
    check("disconnect-operation-history-preserved", record.state == "completed" and record.outcome == "succeeded")
    local identities = false
    for _, item in pairs(s.items) do if item.identity and item.kind ~= "operation" then identities = true end end
    check("disconnect-history-no-live-identities", not identities)
    local replacement = start_page()
    check("disconnect-old-target-invalid-after-replacement", not pcall(invoke, "buff_operate", { action = "snapshot", target = target }))
    check("disconnect-replacement-token", replacement.browser ~= target.browser)
    check("disconnect-replacement-executes", evaluate(replacement, "document.title") == "Adapter fixture")
  end)

  it("preserves oversized snapshot truncation metadata from real Chromium", function()
    setup_failure_test()
    capture_transport()
    local target = start_page()
    evaluate(target, [[document.body.innerHTML = '<main>' + Array.from({length: 6000}, (_, i) => '<p>' + i + ' ' + 'x'.repeat(220) + '</p>').join('') + '</main>'; true]])
    local snapshot = operate("snapshot", { target = target }).value
    check("oversized-snapshot-truncated", snapshot.truncated == true)
    check("oversized-snapshot-original-bytes", type(snapshot.bytes) == "number" and snapshot.bytes > 1048576)
    check("oversized-snapshot-limit", snapshot.limit == 1048576)
    check("oversized-snapshot-empty-rows", #snapshot.rows == 0 and snapshot.total == 0)
    local cached = inspect({ kind = "snapshot", tab = target.tab })
    check("oversized-snapshot-cached-metadata", cached.truncated == true and cached.bytes == snapshot.bytes and cached.limit == snapshot.limit)
    local retained = inspect({ kind = "page", snapshot = snapshot.token })
    check("oversized-snapshot-retained-metadata", retained.truncated == true and retained.bytes == snapshot.bytes and retained.limit == snapshot.limit)
  end)

  it("returns inline results, polls for delayed page values, and reads page state from real Chromium", function()
    setup_failure_test()
    capture_transport()
    local target = start_page()
    sequence = sequence + 1
    local small = invoke("buff_evaluate", { target = target, sequence = sequence, source = "document.title" }).data
    check("inline-result-real", small.value.text == '"Adapter fixture"')
    sequence = sequence + 1
    local large = invoke("buff_evaluate", { target = target, sequence = sequence, source = "'x'.repeat(9000)" }).data
    check("inline-result-large-uses-token", large.value.text == nil and large.value.bytes == 9002)
    evaluate(target, "setTimeout(() => { window.readyLater = 'ready' }, 1200); true")
    local polled = invoke("buff_evaluate", { target = target, source = "window.readyLater || null", poll_ms = 10000 }).data
    sequence = sequence + polled.attempts
    check("poll-real-waits-for-value", polled.value.text == '"ready"' and polled.attempts >= 2 and polled.poll_timed_out == false)
    local state = invoke("buff_page_state", { target = target, text_limit = 100 }).data
    sequence = sequence + 1
    local page = vim.json.decode(state.value.text)
    check("page-state-real-url-title", page.url == fixture("index.html") and page.title == "Adapter fixture")
    check("page-state-real-text", page.text:find("Adapter fixture", 1, true) == 1)
    local fields = {}
    for _, group in ipairs(page.groups) do
      for _, field in ipairs(group.fields) do fields[field.key] = field end
    end
    check("page-state-real-text-field", fields.name and fields.name.type == "text" and fields.name.value == "old")
    check("page-state-real-checkbox", fields.enabled and fields.enabled.checked == false)
    check("page-state-real-select", fields.choice and vim.deep_equal(fields.choice.options, { "a*", "b" }))
    check("page-state-real-button", page.groups[1].form == vim.NIL and page.groups[1].buttons[1] == "Save")
    evaluate(target, "document.querySelector('h1').textContent = 'A\\u{1F600}B'; document.querySelector('#name').value = 'x'.repeat(59) + '\\u{1F600}'; true")
    local split = invoke("buff_page_state", { target = target, text_limit = 100 }).data
    sequence = sequence + 1
    check("page-state-real-surrogate-safe", split.outcome == "succeeded" and inspect({ kind = "status" }).state == "running")
    local cut = vim.json.decode(invoke("buff_page_state", { target = target, text_limit = 100 }).data.value.text)
    sequence = sequence + 1
    local named
    for _, group in ipairs(cut.groups) do for _, field in ipairs(group.fields) do if field.key == "name" then named = field end end end
    check("page-state-real-surrogate-dropped", named and named.value == string.rep("x", 59))
    evaluate(target, "document.title = 'T\\uD800'; document.querySelector('#name').setAttribute('name', 'k\\uDC00\\uDC00'); true")
    local lone = invoke("buff_page_state", { target = target, text_limit = 100 }).data
    sequence = sequence + 1
    check("page-state-real-lone-surrogate-safe", lone.outcome == "succeeded" and inspect({ kind = "status" }).state == "running"
      and vim.json.decode(lone.value.text).title == "T\239\191\189")
    local pay
    for _, group in ipairs(page.groups) do if group.form == "/pay" then pay = group end end
    check("page-state-real-form-group", pay ~= nil and #pay.fields == 5)
    check("page-state-real-password-omitted", fields.password and fields.password.type == "password" and fields.password.value == nil)
    check("page-state-real-card-omitted", fields.card and fields.card.value == nil)
    check("page-state-real-secret-select-unmarked", fields.exp and vim.deep_equal(fields.exp.options, { "01", "07" }))
    check("page-state-real-otp-omitted", fields.otp and fields.otp.value == nil)
    check("page-state-real-revealed-password-omitted", fields.shown and fields.shown.type == "text" and fields.shown.value == nil)
    check("page-state-real-no-secret-text", not state.value.text:find("hunter2", 1, true) and not state.value.text:find("4111", 1, true)
      and not state.value.text:find("123456", 1, true) and not state.value.text:find("revealed-secret", 1, true))
  end)

  it("retains a real evaluation timeout and blocks retries until stop start recovery", function()
    setup_failure_test()
    capture_transport()
    local target = start_page()
    transports[#transports].test_options.timeout = 500
    local backend = require("buff").controller().backend
    local tabs, listed
    backend.list_tabs(function(err, value) assert(not err, err); tabs, listed = value, true end)
    assert(vim.wait(10000, function() return listed end, 5))
    local id
    for _, tab in ipairs(tabs) do if tab.url == fixture("index.html") then id = tab.id end end
    assert(id, "fixture target missing")
    sequence = sequence + 1
    local unknown = invoke("buff_evaluate", { target = target, sequence = sequence,
      source = "window.timeoutCount = (window.timeoutCount || 0) + 1; new Promise(() => {})" }).data
    check("timeout-unknown-outcome", unknown.outcome == "unknown" and unknown.effect == "unknown")
    check("timeout-real-deadline", unknown.error.message:find("CDP deadline exceeded: Runtime.evaluate", 1, true) ~= nil)
    check("timeout-observable-effect", backend_read(id, "window.timeoutCount") == 1)
    local record = inspect({ kind = "operation", operation = unknown.id })
    check("timeout-retained-unknown", record.state == "completed" and record.outcome == "unknown")
    check("timeout-status-barrier", inspect({ kind = "status" }).uncertainty ~= nil)
    sequence = sequence + 1
    local rejected = invoke("buff_evaluate", { target = target, sequence = sequence, source = "window.timeoutCount += 1" }).data
    check("timeout-retry-rejected", rejected.outcome == "rejected" and rejected.error.code == "uncertain_browser")
    check("timeout-retry-no-effect", backend_read(id, "window.timeoutCount") == 1)
    local transport = transports[#transports]
    operate("stop", { target = { browser = target.browser } })
    check("timeout-stop-process-profile-removed", stopped_transport(transport))
    local replacement = start_page()
    check("timeout-recovery-new-browser", replacement.browser ~= target.browser and inspect({ kind = "status" }).uncertainty == nil)
    check("timeout-recovery-executes", evaluate(replacement, "window.recovered = 7") == 7)
  end)

  it("invalidates another session resources when the shared browser stops", function()
    setup_failure_test()
    capture_transport()
    local target = start_page()
    local first = session_buffer
    session_buffer = vim.api.nvim_create_buf(false, true)
    session_buffers[#session_buffers + 1] = session_buffer
    local second_status = inspect({ kind = "status" })
    local second_tab
    for _, tab in ipairs(inspect({ kind = "tabs" }).tabs) do if tab.url == fixture("index.html") then second_tab = tab.tab end end
    assert(second_tab, "shared fixture tab missing")
    local second_target = { browser = second_status.browser, tab = second_tab }
    local snapshot = operate("snapshot", { target = second_target }).value
    check("shared-stop-document-resolves-before-stop", inspect({ kind = "page", snapshot = snapshot.token }).token == snapshot.token)
    local observation = operate("observe", { target = second_target, kind = "console" }).value.observation
    check("shared-stop-observation-resolves-before-stop", inspect({ kind = "events", observation = observation }).observation == observation)
    local second = session_buffer
    session_buffer = first
    operate("stop", { target = { browser = target.browser } })
    session_buffer = second
    check("shared-stop-status", inspect({ kind = "status" }).state == "stopped")
    check("shared-stop-target-invalid", not pcall(invoke, "buff_operate", { action = "snapshot", target = second_target }))
    check("shared-stop-snapshot-invalid", not pcall(inspect, { kind = "page", snapshot = snapshot.token }))
    check("shared-stop-observation-invalid", not pcall(inspect, { kind = "events", observation = observation }))
    local replacement = start_page()
    check("shared-stop-replacement-executes", evaluate(replacement, "document.title") == "Adapter fixture")
    session_buffer = first
  end)

  it("detaches during real reconciliation and retains the completed page effect", function()
    setup_failure_test()
    capture_transport()
    local target = start_page()
    local held = {}
    local backend = require("buff").controller().backend
    wrap(backend, "list_tabs", function(original)
      return function(callback)
        original(function(...)
          hold_callback(held, callback, ...)
        end)
      end
    end)
    sequence = sequence + 1
    local evaluation = begin_invoke("buff_evaluate", { target = target, sequence = sequence,
      source = "window.reconciliationCount = (window.reconciliationCount || 0) + 1" })
    assert(vim.wait(10000, function() return held.deliver ~= nil end, 5), "reconciliation response deadline")
    check("reconciliation-pending", not evaluation.finished())
    evaluation.cancel()
    local detached = evaluation.wait().data
    check("reconciliation-cancel-detaches", detached.state == "observer_detached" and detached.outcome == "unresolved")
    local pending = inspect({ kind = "operation", operation = detached.id })
    check("reconciliation-retained-running", pending.state == "running")
    restorations[#restorations]()
    table.remove(restorations)
    held.deliver()
    local completed
    assert(vim.wait(10000, function()
      completed = inspect({ kind = "operation", operation = detached.id })
      return completed.state == "completed"
    end, 5), "reconciliation completion deadline")
    check("reconciliation-retained-success", completed.outcome == "succeeded" and completed.effect == "completed")
    check("reconciliation-effect-once", evaluate(target, "window.reconciliationCount") == 1)
  end)
  if screenshots then
    it("admits a model suggestion but sends only the human-selected fixture after approval", function()
      setup_failure_test()
      capture_transport()
      local straps = require("straps")
      local state, loop = require("straps.state"), require("straps.loop")
      local directory = vim.fn.tempname()
      local config, key = straps.config, vim.env.ANTHROPIC_API_KEY
      straps.setup({ session_dir = directory, provider = "anthropic", model = "claude-sonnet-4-6", gzip = false })
      vim.env.ANTHROPIC_API_KEY = "straps-buff-test-only"
      restorations[#restorations + 1] = function()
        straps.config, vim.env.ANTHROPIC_API_KEY = config, key
        vim.fn.delete(directory, "rf")
      end
      vim.cmd.runtime("plugin/straps.lua")
      session_buffer = state.new_session()
      local buf = session_buffer
      session_buffers[#session_buffers + 1] = buf
      vim.api.nvim_set_current_buf(buf)
      restorations[#restorations + 1] = function() if loop.running(buf) then loop.stop(buf) end end
      local a = start_page()
      local b = { browser = a.browser, tab = operate("new_tab", {
        target = { browser = a.browser }, url = fixture("destination.html"),
      }).value.tab }
      for _, target in ipairs({ a, b }) do target.document = operate("snapshot", { target = target }).value.document end
      a.document = operate("snapshot", { target = { browser = a.browser, tab = a.tab } }).value.document
      local s = require("straps-buff.session").get(buf, buff_api)
      local raw_b = { browser = s:resolve(b.browser, "browser"), tab = s:resolve(b.tab, "tab"), document = s:resolve(b.document, "document") }
      local captures, bytes, bodies, prompts = {}, {}, {}, {}
      wrap(s.client, "submit", function(original)
        return function(client, request, callback)
          if request.action == "screenshot" then captures[#captures + 1] = request.target end
          return original(client, request, callback)
        end
      end)
      wrap(s.client, "take_screenshot", function(original)
        return function(client, id)
          local png = original(client, id)
          bytes[#bytes + 1] = png
          return png
        end
      end)
      wrap(require("straps.provider_transport"), "system", function()
        return function(_, opts, done)
          bodies[#bodies + 1] = vim.json.decode(opts.stdin)
          local function event(data) opts.stdout(nil, "data: " .. vim.json.encode(data) .. "\n\n") end
          if #bodies == 1 then
            event({ type = "content_block_start", index = 0, content_block = { type = "tool_use", id = "suggest-a", name = "buff_screenshot" } })
            event({ type = "content_block_delta", index = 0, delta = { type = "input_json_delta", partial_json = vim.json.encode({ target = a }) } })
            event({ type = "content_block_stop", index = 0 })
            event({ type = "message_delta", delta = { stop_reason = "tool_use" } })
          else
            event({ type = "content_block_start", index = 0, content_block = { type = "text", text = "" } })
            event({ type = "content_block_delta", index = 0, delta = { type = "text_delta", text = "Fixture response" } })
            event({ type = "content_block_stop", index = 0 })
            event({ type = "message_delta", delta = { stop_reason = "end_turn" } })
          end
          event({ type = "message_stop" })
          local stderr = "\nSTRAPS_HTTP_STATUS:200\n"
          if opts.stderr then opts.stderr(nil, stderr) end
          done({ code = 0, stderr = stderr })
          return { kill = function() end }
        end
      end)
      local decision = 1
      wrap(vim.fn, "confirm", function() return function(prompt)
        prompts[#prompts + 1] = prompt
        return decision
      end end)
      registry.grant(buf, "cap:browser")
      registry.grant(buf, registry.tool_grant_key("buff_screenshot"))
      state.append_text(buf, "Suggest a fixture to capture")
      loop.start(buf)
      assert(vim.wait(10000, function() return not loop.running(buf) end, 5), "suggestion loop deadline")
      local suggested
      for _, message in ipairs(bodies[2] and bodies[2].messages or {}) do
        for _, part in ipairs(type(message.content) == "table" and message.content or {}) do
          if part.type == "tool_result" and part.tool_use_id == "suggest-a" and not part.is_error then
            local ok, result = pcall(vim.json.decode, part.content)
            if ok then suggested = result.suggested end
          end
        end
      end
      check("screenshot-model-suggested-a", vim.deep_equal(suggested, a))
      check("screenshot-suggestion-inert", #captures == 0 and #prompts == 0)

      local label_a, label_b = a.tab .. " / " .. a.document, b.tab .. " / " .. b.document
      wrap(vim.ui, "select", function() return function(items, _, choose)
        for _, item in ipairs(items) do if item.label == label_b then return choose(item) end end
        choose(nil)
      end end)
      state.add_to_trailing_user(buf, "Describe the selected fixture")
      local function attach(review)
        vim.cmd("StrapsCaptureBrowser")
        assert(vim.wait(10000, function() return #prompts == review and not loop.running(buf) end, 5), "screenshot review deadline")
        check("screenshot-consent-" .. review, prompts[review]:find("Target: " .. label_b .. "\n", 1, true)
          and not prompts[review]:find(label_a, 1, true))
      end
      attach(1)
      check("screenshot-cancel-sends-nothing", #bodies == 2)
      decision = 2
      attach(2)
      check("screenshot-captured-b", #captures == 2 and vim.deep_equal(captures[1], raw_b) and vim.deep_equal(captures[2], raw_b))
      local images = {}
      for request, body in ipairs(bodies) do
        for _, message in ipairs(body.messages) do
          for _, part in ipairs(type(message.content) == "table" and message.content or {}) do
            if part.type == "image" then images[#images + 1] = { request = request, source = part.source } end
          end
        end
      end
      check("screenshot-approval-sends-b-once", #bodies == 3 and #images == 1 and images[1].request == 3
        and #bytes == 2 and require("straps.png").inspect(bytes[2]) and images[1].source.data == vim.base64.encode(bytes[2]))
      local pixel = evaluate({ browser = a.browser, tab = a.tab }, ([[
        (async () => {
          const image = new Image(); image.src = 'data:image/png;base64,%s'; await image.decode();
          const ctx = document.createElement('canvas').getContext('2d');
          ctx.drawImage(image, 0, 0, 1, 1, 0, 0, 1, 1);
          return [...ctx.getImageData(0, 0, 1, 1).data].join(',');
        })()
      ]]):format(images[1].source.data))
      check("screenshot-approved-pixel-is-b", pixel == "17,102,51,255")
    end)
  end
  it("runs local browser operations and exposes their observable results", function()
    require("buff").setup({ chrome = vim.env.BUFF_CHROME, headless = true, timeout = 10000 })
    require("straps-buff").setup()
    session_buffer = vim.api.nvim_create_buf(false, true)
    sequence = 0
    local before = inspect({ kind = "status" })
    check("cached-inspection-does-not-start", before.state == "stopped" and before.browser == nil)
    check("dependency-version", before.version == 1)
    local status = operate("start", { options = { headless = true } }).value
    check("start-browser-token", type(status.browser) == "string")
    local browser = { browser = status.browser }
    local tab = operate("new_tab", { target = browser, url = fixture("index.html") }).value.tab
    local target = { browser = status.browser, tab = tab }
    check("new-tab-token", type(tab) == "string")
    local listed = false
    for _, entry in ipairs(inspect({ kind = "tabs" }).tabs) do
      if entry.tab == tab and entry.url == fixture("index.html") then listed = true end
    end
    check("tab-list-local-url", listed)
    local snapshot = operate("snapshot", { target = target }).value
    local rows = {}
    for _, row in ipairs(snapshot.rows) do
      if row.kind or row.role == "button" or row.role == "link" then rows[row.name] = row end
    end
    local heading = false
    for _, row in ipairs(snapshot.rows) do
      if row.name == "Adapter fixture" and row.role == "heading" then heading = true end
    end
    check("snapshot-heading", heading)
    local function node(name)
      return { browser = status.browser, tab = tab, document = snapshot.document, node = rows[name].node }
    end
    check("snapshot-text", rows.Name.kind == "text" and rows.Name.value == "old")
    check("snapshot-checkbox", rows.Enabled.kind == "checkbox" and rows.Enabled.checked == false)
    check("snapshot-select", rows.Choice.kind == "select")
    local console = operate("observe", { target = target, kind = "console" }).value.observation
    local network = operate("observe", { target = target, kind = "network" }).value.observation
    operate("set_control", { target = node("Name"), kind = "text", value = "edited" })
    check("text-control-effect", evaluate(target, "document.querySelector('#name').value") == "edited")
    operate("set_control", { target = node("Enabled"), kind = "checkbox", value = true })
    check("checkbox-control-effect", evaluate(target, "document.querySelector('#enabled').checked") == true)
    operate("set_control", { target = node("Choice"), kind = "select", value = "b" })
    check("select-control-effect", evaluate(target, "document.querySelector('#choice').value") == "b")
    operate("activate", { target = node("Save") })
    check("activation-output", evaluate(target, "document.querySelector('#saved').textContent") == "Saved edited")
    check("activation-count", evaluate(target, "window.saveCount") == 1)
    local duplicate = pcall(invoke, "buff_evaluate", { target = target, source = "window.saveCount++", sequence = sequence })
    check("duplicate-evaluation-rejected", not duplicate)
    check("duplicate-evaluation-no-effect", evaluate(target, "window.saveCount") == 1)
    check("intentional-evaluation-first", evaluate(target, "window.saveCount += 1") == 2)
    check("intentional-evaluation-repeat", evaluate(target, "window.saveCount += 1") == 3)
    local failing_source = "window.errorCount = (window.errorCount || 0) + 1; throw new Error('fixture-exception')"
    sequence = sequence + 1
    local failed = invoke("buff_evaluate", { target = target, source = failing_source, sequence = sequence }).data
    check("evaluation-exception-outcome", failed.outcome == "failed")
    check("evaluation-exception-message", failed.error.message:find("fixture-exception", 1, true) ~= nil)
    check("evaluation-exception-effect", evaluate(target, "window.errorCount") == 1)
    sequence = sequence + 1
    local repeated = invoke("buff_evaluate", { target = target, source = failing_source, sequence = sequence }).data
    check("evaluation-repeat-error-outcome", repeated.outcome == "failed")
    check("evaluation-repeat-error-effect", evaluate(target, "window.errorCount") == 2)
    local function event_contains(observation, text)
      local events = inspect({ kind = "events", observation = observation })
      for _, event in ipairs(events.events) do
        if vim.json.encode(event.value):find(text, 1, true) then return true end
      end
      return false
    end
    check("console-event", vim.wait(3000, function() return event_contains(console, "fixture-saved") end, 10))
    local path = vim.fn.tempname()
    exports[#exports + 1] = path
    local exported = invoke("buff_export", { observation = console, path = path }).data
    check("export-completed", exported.outcome == "succeeded")
    local contents = table.concat(vim.fn.readfile(path), "\n")
    check("export-content", contents:find("fixture-saved", 1, true) ~= nil)
    check("export-mode", vim.fn.getfperm(path) == "rw-------")
    local overwrite = invoke("buff_export", { observation = console, path = path }).data
    check("export-overwrite-refused", overwrite.outcome ~= "succeeded")
    check("export-existing-unchanged", table.concat(vim.fn.readfile(path), "\n") == contents)
    vim.fn.delete(path)
    local view = invoke("buff_view", { kind = "page", command = "open", target = target }).data
    check("page-view-open", view.outcome == "succeeded" and vim.api.nvim_buf_is_valid(view.value.bufnr))
    local buf = view.value.bufnr
    check("page-view-uri", vim.api.nvim_buf_get_name(buf):match("^browser://.+/page$") ~= nil)
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "unsaved fixture edit" })
    local function view_state()
      for _, item in ipairs(inspect({ kind = "views" }).views) do if item.bufnr == buf then return item end end
    end
    check("dirty-view-reported", view_state().modified == true)
    local refresh = invoke("buff_operate", { action = "refresh_view", target = { view = view.value.view } }).data
    check("dirty-refresh-refused", refresh.outcome ~= "succeeded")
    check("dirty-edit-preserved", vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == "unsaved fixture edit")
    operate("discard_view", { target = { view = view.value.view } })
    check("discard-clears-modified", view_state().modified == false)
    check("discard-restores-content", vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] ~= "unsaved fixture edit")
    operate("refresh_view", { target = { view = view.value.view } })
    check("refresh-view-current", not view_state().stale)
    local page_target = { view = view.value.view }
    local enabled_line
    local before_save = (buff_api.features or {}).document_order and "combobox Choice\t" or "checkbox Enabled\t"
    for line, text in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
      if text:find(before_save, 1, true) then enabled_line = line end
    end
    vim.api.nvim_win_set_cursor(0, { enabled_line, 0 })
    invoke("buff_view", { kind = "page", command = "next", target = page_target })
    check("page-next-save", vim.api.nvim_get_current_line() == "button Save")
    invoke("buff_view", { kind = "page", command = "previous", target = page_target })
    check("page-previous-enabled", vim.api.nvim_win_get_cursor(0)[1] == enabled_line)
    local page_win = vim.api.nvim_get_current_win()
    invoke("buff_view", { kind = "page", command = "help", target = page_target })
    local help_win = vim.api.nvim_get_current_win()
    check("page-help-window", help_win ~= page_win and vim.api.nvim_win_get_config(help_win).relative == "editor")
    check("page-help-content", table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"):find("previous actionable row", 1, true) ~= nil)
    vim.api.nvim_win_close(help_win, true)
    for _, kind in ipairs({ "tabs", "eval", "console", "network" }) do
      local opened = invoke("buff_view", { kind = kind, command = "open", target = target }).data
      check(kind .. "-view-open", opened.outcome == "succeeded" and vim.api.nvim_buf_is_valid(opened.value.bufnr))
      local expected = kind == "tabs" and "^browser://tabs$" or "^browser://.+/" .. kind .. "$"
      check(kind .. "-view-uri", vim.api.nvim_buf_get_name(opened.value.bufnr):match(expected) ~= nil)
      check(kind .. "-view-visible", vim.api.nvim_get_current_buf() == opened.value.bufnr)
    end
    operate("follow", { target = node("Destination") })
    check("follow-local-destination", evaluate(target, "location.href") == fixture("destination.html"))
    check("network-event", vim.wait(3000, function() return event_contains(network, "Network.") end, 10))
    local replacement = operate("snapshot", { target = target }).value
    check("replacement-document", replacement.document ~= snapshot.document)
    local stale = invoke("buff_operate", { action = "activate", target = node("Save") }).data
    check("stale-node-rejected", stale.outcome ~= "succeeded")
    operate("navigate", { target = target, url = fixture("index.html") })
    check("navigate-local-fixture", evaluate(target, "document.title") == "Adapter fixture")
    operate("unobserve", { observation = console })
    operate("unobserve", { observation = network })
    operate("close_tab", { target = target })
    local found = false
    for _, entry in ipairs(inspect({ kind = "tabs" }).tabs) do if entry.tab == tab then found = true end end
    check("closed-tab-absent", not found)
    local released = invoke("buff_release", {})
    check("release-response", released.released == true)
    local remaining = inspect({ kind = "status" })
    check("release-keeps-browser", remaining.browser ~= nil and remaining.state == "running")
    operate("stop", { target = { browser = remaining.browser } })
    check("stop-state", inspect({ kind = "status" }).state == "stopped")
    local restarted = operate("start", { options = { headless = true } }).value
    check("restart-new-browser-token", restarted.browser ~= remaining.browser)
    operate("stop", { target = { browser = restarted.browser } })
  end)
end)
