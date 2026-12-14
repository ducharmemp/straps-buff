require("straps").setup({})
local registry = require("straps.registry")
local tools = require("straps-buff.tools")
local sessions = require("straps-buff.session")
local calls, clients, buffer, context, cancelled
local browser, tab, document, node = {}, {}, {}, {}
local assertion = 0
local function check(value, message)
  assertion = assertion + 1
  if tonumber(vim.env.STRAPS_BUFF_INVERT) == assertion then value, message = not value, "COUNTERFACTUAL=" .. assertion .. ": " .. message end
  assert(value, message)
end
teardown(function() print("ASSERTIONS=" .. assertion) end)
local function invoke(name, input)
  return vim.json.decode(tools.call(name, input, context))
end
before_each(function()
  calls, clients = {}, 0
  cancelled = false
  package.loaded["buff.api"] = { version = function() return 1 end, client = function(options)
    clients = clients + 1
    check(options.interaction == "noninteractive", "interactive client")
    return {
      inspect = function(_, request)
        calls[#calls + 1] = request
        return { browser = browser, tab = tab, document = document, node = node }
      end,
      submit = function(_, request, callback)
        calls[#calls + 1] = request
        callback({ id = {}, action = request.action, state = "completed", outcome = "succeeded", value = request.action == "evaluate" and { result = "ok" } or "ok" })
        return { id = {}, cancel_observation = function() cancelled = true end }
      end,
      release = function() calls[#calls + 1] = { action = "release" } end,
      on_observation_disposed = function() return function() end end,
    }
  end }
  buffer = vim.api.nvim_create_buf(false, true)
  context = { bufnr = buffer, await = function(start)
    local result
    start(function(value) result = value end)
    return result
  end, on_cancel = function(callback) context.cancel = callback end, cancelled = function() return false end }
end)
after_each(function() vim.api.nvim_buf_delete(buffer, { force = true }) end)
it("registers default tools without redefining unchanged setup and skips unsupported features", function()
  local plugin = require("straps-buff")
  plugin.setup()
  local versions = {}
  for _, spec in ipairs(tools.specs) do
    local entry = registry.get("tool." .. spec.name)
    if spec.feature then
      check(entry == nil, "registered " .. spec.name .. " without Buff feature " .. spec.feature)
    else
      check(entry.capability == spec.capability, "wrong capability for " .. spec.name)
      versions[spec.name] = entry.version
    end
  end
  plugin.setup()
  for name, version in pairs(versions) do check(registry.get("tool." .. name).version == version, "setup redefined " .. name) end
end)
it("serializes provider-compatible schemas and retains variant validation", function()
  require("straps.provider").register()
  local serialized = vim.json.decode(vim.json.encode(registry.call("fn.build_tools")))
  local by_name = {}
  for _, tool in ipairs(serialized) do by_name[tool.name] = tool.input_schema end
  for name, required in pairs({ buff_inspect = "kind", buff_operate = "action", buff_export = "path" }) do
    local schema = by_name[name]
    check(schema and schema.type == "object" and not schema.anyOf and not schema.oneOf and not schema.allOf, name .. " root schema")
    check(schema.additionalProperties == false and #schema.required == 1 and schema.required[1] == required, name .. " required fields")
  end
  local function alternatives(schema, field)
    local result = {}
    for _, choice in ipairs(schema.properties[field].anyOf or { schema.properties[field] }) do
      for _, value in ipairs(choice.enum or {}) do result[value] = true end
    end
    return result
  end
  local kinds = alternatives(by_name.buff_inspect, "kind")
  for _, kind in ipairs({ "status", "tabs", "views", "operations", "list_page", "snapshot", "events", "operation", "page", "result" }) do
    check(kinds[kind], "missing inspect kind " .. kind)
  end
  local actions = alternatives(by_name.buff_operate, "action")
  for _, action in ipairs({ "start", "stop", "new_tab", "navigate", "close_tab", "snapshot", "activate", "follow", "set_control", "refresh_view", "discard_view", "observe", "unobserve" }) do
    check(actions[action], "missing action " .. action)
  end
  local limits = by_name.buff_inspect.properties.limit.anyOf
  check(limits and limits[1].maximum == 200 and limits[2].maximum == 60000, "inspect limits")
  check(by_name.buff_operate.properties.target.anyOf ~= nil, "target alternatives missing")
  check(by_name.buff_export.properties.observation and by_name.buff_export.properties.target, "export alternatives missing")
  for _, case in ipairs({
    { "buff_inspect", { kind = "result", result = "r", limit = 60000 }, true },
    { "buff_inspect", { kind = "page", snapshot = "s", limit = 201 }, false },
    { "buff_inspect", { kind = "unknown" }, false },
    { "buff_operate", { action = "navigate", target = { tab = "t" }, url = "url" }, true },
    { "buff_operate", { action = "navigate", target = { tab = "t" } }, false },
    { "buff_operate", { action = "start", extra = true }, false },
    { "buff_export", { path = "p", observation = "o" }, true },
    { "buff_export", { path = "p", target = { view = "v" } }, true },
    { "buff_export", { path = "p" }, false },
    { "buff_export", { path = "p", observation = "o", target = { view = "v" } }, false },
  }) do
    check(pcall(tools.validate, case[1], case[2]) == case[3], "validation " .. vim.inspect(case))
  end
end)
it("keeps inspection cached and resolves opaque targets for execution", function()
  local data = invoke("buff_inspect", { kind = "status" }).data
  check(type(data.browser) == "string", "browser identity exposed")
  check(#calls == 1 and calls[1].kind == "status", "inspection dispatched work")
  invoke("buff_operate", { action = "stop", target = { browser = data.browser } })
  check(calls[2].target.browser == browser, "target identity changed")
  check(calls[2].action == "stop", "stop action changed")
end)
it("rejects unknown fields and invalid action combinations before client creation", function()
  local invalid = {
    { "buff_operate", { action = "start", confirmed = true } },
    { "buff_operate", { action = "stop", target = {} } },
    { "buff_operate", { action = "navigate", target = { tab = "x" } } },
    { "buff_operate", { action = "set_control", target = { tab = "x", document = "y", node = "z" }, kind = "checkbox", value = "yes" } },
    { "buff_evaluate", { target = { tab = "x" }, sequence = 1, source = string.rep("x", 65537) } },
    { "buff_release", { browser = "x" } },
    { "buff_inspect", { kind = "page", snapshot = "x", limit = 201 } },
    { "buff_view", { kind = "page", command = "open" } },
    { "buff_view", { kind = "tabs", command = "help" } },
  }
  for _, case in ipairs(invalid) do check(not pcall(invoke, case[1], case[2]), "invalid input accepted") end
  check(clients == 0, "invalid arguments created client")
end)
it("retains evaluation results and refuses sequence reuse", function()
  local data = invoke("buff_inspect", { kind = "status" }).data
  local result = invoke("buff_evaluate", { target = { tab = data.tab }, sequence = 1, source = "1+1" })
  local token = result.data.value.result
  check(invoke("buff_inspect", { kind = "result", result = token }).text == '"ok"', "evaluation result lost")
  check(not pcall(invoke, "buff_evaluate", { target = { tab = data.tab }, sequence = 1, source = "1+1" }), "duplicate evaluation admitted")
  check(#calls == 2, "duplicate evaluation dispatched")
end)
it("cancellation detaches operation without stopping the browser", function()
  invoke("buff_operate", { action = "start" })
  context.cancel()
  check(cancelled, "cancel handler not registered")
  check(#calls == 1 and calls[1].action == "start", "cancel dispatched stop")
end)
it("release affects only the caller and never creates a browser client", function()
  invoke("buff_release", {})
  check(clients == 0, "release created client")
  invoke("buff_inspect", { kind = "status" })
  invoke("buff_release", {})
  check(calls[2].action == "release", "client not released")
  check(#calls == 2, "release dispatched additional operation")
end)
it("declares browser capability for effectful tools and read for inspection", function()
  local expected = { buff_inspect = "read", buff_operate = "browser", buff_evaluate = "browser", buff_view = "exec",
    buff_export = "browser", buff_release = "browser", buff_page_state = "browser", buff_goto = "browser", buff_page = "browser",
    buff_act = "browser", buff_read = "browser" }
  for _, spec in ipairs(tools.specs) do check(spec.capability == expected[spec.name], "capability " .. spec.name) end
end)
it("names the failing field and the selected variant in validation errors", function()
  local function message(name, input)
    local ok, err = pcall(tools.validate, name, input)
    check(not ok, "invalid input accepted: " .. vim.inspect(input))
    return err
  end
  local cases = {
    { "buff_operate", { action = "navigate", target = { tab = "t" } },
      "straps-buff: buff_operate: action=navigate requires target.tab and url (missing url)" },
    { "buff_operate", { action = "navigate", target = { tab = "t", view = "v" }, url = "u" },
      "straps-buff: buff_operate: action=navigate does not accept target.view; accepted fields: target.tab url [target.browser]" },
    { "buff_operate", { action = "start", confirmed = true },
      "straps-buff: buff_operate: action=start does not accept confirmed; accepted fields: [options.headless]" },
    { "buff_operate", { action = "bogus" },
      "straps-buff: buff_operate: action=bogus is not one of start|stop|new_tab|navigate|close_tab|snapshot|activate|follow|set_control|refresh_view|discard_view|observe|unobserve" },
    { "buff_operate", { action = "set_control", target = { tab = "x", document = "y", node = "z" }, kind = "checkbox", value = "yes" },
      "straps-buff: buff_operate: action=set_control kind=checkbox requires value to be a boolean" },
    { "buff_inspect", { kind = "snapshot" }, "straps-buff: buff_inspect requires tab or target; accepted forms: tab | target.tab" },
    { "buff_inspect", { kind = "page", snapshot = "x", limit = 201 },
      "straps-buff: buff_inspect: limit must be an integer from 1 to 200" },
    { "buff_view", { kind = "page", command = "open" },
      "straps-buff: buff_view: command=open kind=page requires target.tab (missing target)" },
    { "buff_view", { kind = "tabs", command = "help", target = {} },
      "straps-buff: buff_view: command=help kind=tabs requires target.view (missing target.view)" },
    { "buff_export", { path = "p" },
      "straps-buff: buff_export requires observation or target; accepted forms: observation path | target.observation path | target.view path [target.browser]" },
    { "buff_export", { path = "p", observation = "o", target = { view = "v" } },
      "straps-buff: buff_export: target and observation cannot be combined; accepted forms: observation path | target.observation path | target.view path [target.browser]" },
    { "buff_release", { browser = "x" }, "straps-buff: buff_release does not accept browser; accepted fields: none" },
  }
  for _, case in ipairs(cases) do
    local err = message(case[1], case[2])
    check(err == case[3], "message mismatch: " .. tostring(err))
  end
end)
it("generates per-variant field lists in tool descriptions", function()
  local docs = {}
  for _, spec in ipairs(tools.specs) do docs[spec.name] = spec.doc end
  for name, fragment in pairs({
    buff_operate = "action=navigate: target.tab url [target.browser];",
    buff_inspect = "kind=snapshot: tab;",
    buff_view = "command=open kind=page|eval|console|network: target.tab [",
    buff_export = "observation path | target.observation path | target.view path [target.browser]",
    buff_evaluate = "target.tab source [target.browser sequence delay_ms poll_ms]",
    buff_page_state = "target.tab [target.browser delay_ms text_limit]",
  }) do
    check(docs[name]:find(fragment, 1, true) ~= nil, name .. " description lacks " .. fragment)
  end
  check(docs.buff_inspect:find("Stop without a target", 1, true) == nil, "inspect describes stop")
  check(docs.buff_operate:find("stop without a target is accepted only during startup", 1, true) ~= nil, "operate lacks stop rule")
end)
it("retains the first 256KiB of an oversized evaluation result and marks it truncated", function()
  local data = invoke("buff_inspect", { kind = "status" }).data
  local s = sessions.get(buffer, require("buff.api"))
  local text = string.rep("a", sessions.limits.result - 2) .. "é" .. string.rep("b", 8)
  s.client.submit = function(_, request, callback)
    callback({ id = {}, action = request.action, state = "completed", outcome = "succeeded", value = { result = text } })
    return { id = {}, cancel_observation = function() end }
  end
  local value = invoke("buff_evaluate", { target = { tab = data.tab }, sequence = 1, source = "x" }).data.value
  check(value.truncated == true, "oversized result not marked truncated")
  check(value.bytes == #vim.json.encode(text), "original byte count lost")
  check(value.retained_bytes == sessions.limits.result - 1, "retained byte count did not stop before the split character")
  local retained = s:resolve(value.result, "result")
  check(#retained == sessions.limits.result - 1 and retained == vim.json.encode(text):sub(1, sessions.limits.result - 1), "prefix not retained")
  check(value.text == nil, "truncated result returned inline")
end)
it("returns small evaluation results inline and keeps escaped-large results behind the token", function()
  local data = invoke("buff_inspect", { kind = "status" }).data
  local s = sessions.get(buffer, require("buff.api"))
  local small = invoke("buff_evaluate", { target = { tab = data.tab }, source = "x" }).data
  check(small.value.text == '"ok"', "small result not inline")
  check(small.value.result ~= nil and s:resolve(small.value.result, "result") == '"ok"', "inline result lost its token")
  local quoted = string.rep('"', 3000)
  s.client.submit = function(_, request, callback)
    callback({ id = {}, action = request.action, state = "completed", outcome = "succeeded", value = { result = quoted } })
    return { id = {}, cancel_observation = function() end }
  end
  local escaped = invoke("buff_evaluate", { target = { tab = data.tab }, source = "x" }).data
  check(#vim.json.encode(quoted) <= sessions.limits.inline and escaped.value.text == nil, "result inlined past its escaped size")
  check(s:resolve(escaped.value.result, "result") == vim.json.encode(quoted), "escaped result not retained")
  local record = { id = {}, action = "evaluate", state = "completed", outcome = "succeeded", value = { result = 5 } }
  s.client.operation = function() return record end
  local operation = s:store("operation", record.id, true)
  local inspected = invoke("buff_inspect", { kind = "operation", target = { operation = operation } }).data
  check(inspected.value.text == "5", "operation inspection lacks inline text")
end)
it("notifies the human when stop or discard_view succeeds", function()
  local notices = {}
  local original = vim.notify
  vim.notify = function(message, level) notices[#notices + 1] = { message, level } end
  local s = sessions.get(buffer, require("buff.api"))
  local b, v = s:store("browser", browser, true), s:store("view", {}, true)
  local ok, err = pcall(function()
    invoke("buff_operate", { action = "stop", target = { browser = b } })
    invoke("buff_operate", { action = "discard_view", target = { view = v } })
    invoke("buff_operate", { action = "start" })
  end)
  vim.notify = original
  assert(ok, err)
  check(#notices == 2, "wrong notice count " .. #notices)
  check(notices[1][1] == "straps-buff: browser stopped by session " .. buffer and notices[1][2] == vim.log.levels.INFO, "stop notice")
  check(notices[2][1] == "straps-buff: view discarded by session " .. buffer and notices[2][2] == vim.log.levels.INFO, "discard notice")
end)
it("warns about unknown setup options and accepts an options table", function()
  local notices = {}
  local original = vim.notify
  vim.notify = function(message, level) notices[#notices + 1] = { message, level } end
  local ok, err = pcall(require("straps-buff").setup, { colour = true })
  vim.notify = original
  check(ok, "setup rejected options table: " .. tostring(err))
  check(#notices == 1 and notices[1][1] == "straps-buff: unknown option colour" and notices[1][2] == vim.log.levels.WARN,
    "unknown option warning missing")
end)
it("paginates completed snapshots without rewriting browser-controlled JSON keys", function()
  local s = sessions.get(buffer, require("buff.api"))
  local rows = {}
  for index = 1, 401 do rows[index] = { node = {}, name = tostring(index) } end
  s.client.submit = function(_, request, callback)
    local value = request.action == "snapshot" and { tab = tab, document = document, rows = rows }
      or { result = { tab = { arbitrary = "browser text" }, node = "not an identity" } }
    callback({ id = {}, action = request.action, state = "completed", outcome = "succeeded", value = value })
    return { id = {}, cancel_observation = function() end }
  end
  local t = s:store("tab", tab, true)
  local result = invoke("buff_operate", { action = "snapshot", target = { tab = t } })
  check(#result.data.value.rows == 200, "completed snapshot not paginated")
  check(result.data.value.next_offset == 201, "snapshot cursor missing")
  check(s:resolve(result.data.value.rows[1].node, "node") == rows[1].node, "snapshot node identity lost")
  local page = invoke("buff_inspect", { kind = "page", snapshot = result.data.value.token, offset = 401 })
  check(page.rows[1].name == "401", "retained snapshot page changed")
  result = invoke("buff_evaluate", { target = { tab = t }, sequence = 1, source = "arbitrary" })
  local text = invoke("buff_inspect", { kind = "result", result = result.data.value.result }).text
  check(vim.json.decode(text).node == "not an identity", "evaluation JSON tokenized")
  check(vim.json.decode(text).tab.arbitrary == "browser text", "evaluation object changed")
end)
it("bounds cached event pages and reports sequence gaps without interpreting event JSON", function()
  local s = sessions.get(buffer, require("buff.api"))
  local observation = s:store("observation", {}, true)
  s.client.inspect = function()
    local events = {}
    for index = 10, 240 do events[#events + 1] = { sequence = index, value = { node = { tab = "raw" } } } end
    return { events = events, dropped = 9, observation = s:resolve(observation, "observation") }
  end
  local result = invoke("buff_inspect", { kind = "events", observation = observation, offset = 1 }).data
  check(#result.events == 200, "event page exceeds row cap")
  check(result.gap and result.dropped == 9, "event gap missing")
  check(result.next_offset == 210, "event cursor wrong")
  check(result.events[1].value.node.tab == "raw", "event JSON tokenized")
  result = invoke("buff_inspect", { kind = "events", observation = observation, offset = 210 }).data
  check(#result.events == 31 and not result.gap, "last event page wrong")
end)
it("cancellation before submission never dispatches", function()
  context.cancelled = function() return true end
  local result = invoke("buff_operate", { action = "start" })
  check(result.data.outcome == "cancelled", "cancellation outcome missing")
  check(#calls == 0, "already cancelled context dispatched")
end)
it("retains submitted operation identities even when observation cancels before completion", function()
  local s = sessions.get(buffer, require("buff.api"))
  local identity = {}
  local removed = false
  s.client.submit = function()
    return { id = identity, cancel_observation = function() removed = true end }
  end
  context.await = function(start)
    local result
    start(function(value) result = value end)
    context.cancel()
    return result
  end
  local detached = invoke("buff_operate", { action = "start" }).data
  check(detached.observer_detached == true and detached.state == "observer_detached", "cancel did not resolve detached record")
  check(detached.outcome == "unresolved" and detached.effect == "unresolved", "cancel claimed an execution outcome")
  local list = invoke("buff_inspect", { kind = "operations" })
  check(removed, "queued cancellation not forwarded")
  check(#list.operations == 1, "submitted operation not queryable after cancellation")
  s.client.operation = function(_, id)
    check(id == identity, "operation lookup lost identity")
    return { id = id, action = "start", state = "completed", outcome = "cancelled", effect = "none" }
  end
  local record = invoke("buff_inspect", { kind = "operation", operation = list.operations[1] }).data
  check(record.outcome == "cancelled", "operation outcome lost")
end)
it("keeps evaluation result pages within byte bounds after JSON escaping", function()
  local s = sessions.get(buffer, require("buff.api"))
  local token = s:store("result", string.rep('"', 60000))
  local output = tools.call("buff_inspect", { kind = "result", result = token, limit = 60000 }, context)
  check(#output <= 65536, "escaped evaluation result exceeded output limit")
  check(vim.json.decode(output).next_offset ~= nil, "escaped result lost continuation")
end)
it("forwards every supported operation without changing its arguments", function()
  local s = sessions.get(buffer, require("buff.api"))
  local b, t, d, n = s:store("browser", browser, true), s:store("tab", tab, true),
    s:store("document", document, true), s:store("node", node, true)
  local view, observation = {}, {}
  local v, o = s:store("view", view, true), s:store("observation", observation, true)
  local requests = {
    { action = "start", options = { headless = true } },
    { action = "stop", target = { browser = b } },
    { action = "new_tab", target = { browser = b }, url = "about:blank" },
    { action = "navigate", target = { tab = t }, url = "https://example.test" },
    { action = "close_tab", target = { tab = t } },
    { action = "snapshot", target = { tab = t } },
    { action = "activate", target = { tab = t, document = d, node = n } },
    { action = "follow", target = { tab = t, document = d, node = n } },
    { action = "set_control", target = { tab = t, document = d, node = n }, kind = "text", value = "hello" },
    { action = "set_control", target = { tab = t, document = d, node = n }, kind = "checkbox", value = false },
    { action = "set_control", target = { tab = t, document = d, node = n }, kind = "select", value = { "a", "b" } },
    { action = "refresh_view", target = { view = v } },
    { action = "discard_view", target = { view = v } },
    { action = "observe", target = { tab = t }, kind = "console" },
    { action = "observe", target = { tab = t }, kind = "network" },
    { action = "unobserve", observation = o },
  }
  local originals = { browser = browser, tab = tab, document = document, node = node, view = view }
  for index, request in ipairs(requests) do
    invoke("buff_operate", request)
    check(calls[index].action == request.action, "operation action changed")
    if request.target then
      for key in pairs(request.target) do check(calls[index].target[key] == originals[key], "operation target changed") end
    end
    if request.kind then check(calls[index].kind == request.kind, "operation kind changed") end
    if request.value ~= nil then check(vim.deep_equal(calls[index].value, request.value), "control value changed") end
    if request.url then check(calls[index].url == request.url, "navigation URL changed") end
    if request.options then check(calls[index].options.headless == true, "startup option changed") end
    if request.observation then check(calls[index].observation == observation, "observation identity changed") end
  end
end)
it("expires retained resources when inspection discovers browser replacement", function()
  local old = invoke("buff_inspect", { kind = "status" }).data
  local s = sessions.get(buffer, require("buff.api"))
  local result = s:store("result", "old")
  local replacement = {}
  s.client.inspect = function() return { browser = replacement } end
  local fresh = invoke("buff_inspect", { kind = "status" }).data
  check(not pcall(s.resolve, s, old.tab, "tab"), "replacement retained old target")
  check(not pcall(s.resolve, s, result, "result"), "replacement retained old result")
  check(s:resolve(fresh.browser, "browser") == replacement, "replacement browser identity lost")
end)
it("reserves operation retention before effectful dispatch", function()
  local s = sessions.get(buffer, require("buff.api"))
  for _ = 1, sessions.limits.handles do s:store("node", {}, true) end
  check(not pcall(invoke, "buff_operate", { action = "start" }), "dispatch admitted without operation capacity")
  check(#calls == 0, "retention failure happened after dispatch")
end)
it("reserves primary resource identities and reports reconciliation capacity failures", function()
  local s = sessions.get(buffer, require("buff.api"))
  local t = s:store("tab", tab, true)
  local b = s:store("browser", browser, true)
  local cases = {
    { "buff_operate", { action = "start" }, "browser" },
    { "buff_operate", { action = "new_tab", target = { browser = b }, url = "about:blank" }, "tab" },
    { "buff_operate", { action = "observe", target = { tab = t }, kind = "console" }, "observation" },
    { "buff_operate", { action = "observe", target = { tab = t }, kind = "network" }, "observation" },
  }
  for _, kind in ipairs({ "tabs", "page", "eval", "console", "network" }) do
    cases[#cases + 1] = { "buff_view", { kind = kind, command = "open", target = { tab = t } }, "view" }
  end
  local original = sessions.limits.handles
  local ok, err = pcall(function()
    for _, case in ipairs(cases) do
      local dispatched, identity, operation = 0, {}, {}
      s.client.submit = function(_, request, callback)
        dispatched = dispatched + 1
        callback({ id = operation, action = request.action, state = "completed", outcome = "succeeded", effect = "completed",
          value = { [case[3]] = identity }, reconciliation = { views = { { view = {}, tab = {} } } } })
        return { id = operation, cancel_observation = function() end }
      end
      sessions.limits.handles = s.handle_count + 1
      check(not pcall(invoke, case[1], case[2]), "resource admitted with only operation capacity: " .. case[3])
      check(dispatched == 0, "resource dispatched before capacity check: " .. case[3])
      sessions.limits.handles = s.handle_count + 2
      local result = invoke(case[1], case[2]).data
      check(dispatched == 1, "minimal reservation blocked resource: " .. case[3])
      check(s:resolve(result.value[case[3]], case[3]) == identity, "resource identity lost at capacity: " .. case[3])
      check(s:resolve(result.id, "operation") == operation, "operation recovery identity lost")
      check(result.response_error ~= nil and result.outcome == "succeeded" and result.effect == "completed", "serialization failure hid execution outcome")
      s:remove(result.value[case[3]])
      s:remove(result.id)
    end
  end)
  sessions.limits.handles = original
  assert(ok, err)
end)
it("protects pending operation reservations from sweeping and history eviction", function()
  local s = sessions.get(buffer, require("buff.api"))
  local pending, identity = nil, {}
  s.client.submit = function(_, _, callback)
    pending = callback
    return { id = identity, cancel_observation = function() end }
  end
  context.await = function(start)
    local result
    start(function(value) result = value end)
    local token = s.reverse[identity]
    s.items[token].created = -1000
    for _ = 1, 129 do s:store("operation", {}, true) end
    check(s.items[token] ~= nil, "pending operation reservation evicted")
    pending({ id = identity, action = "start", state = "completed", outcome = "succeeded", value = { browser = {} } })
    return result
  end
  local result = invoke("buff_operate", { action = "start" }).data
  check(s:resolve(result.id, "operation") == identity, "pending recovery identity lost")
  check(type(result.value.browser) == "string", "pending primary reservation lost")
end)
it("returns operation recovery when snapshots or evaluation results cannot be retained", function()
  local s = sessions.get(buffer, require("buff.api"))
  local t = s:store("tab", tab, true)
  local original_handles, original_client = sessions.limits.handles, sessions.limits.client
  local ok, err = pcall(function()
    for _, action in ipairs({ "snapshot", "evaluate" }) do
      local operation = {}
      s.client.submit = function(_, request, callback)
        callback({ id = operation, action = action, state = "completed", outcome = "succeeded", effect = "completed",
          value = action == "snapshot" and { tab = tab, document = {}, rows = { { node = {} } } } or { result = "hello" } })
        return { id = operation, cancel_observation = function() end }
      end
      sessions.limits.handles = s.handle_count + 1
      sessions.limits.client = s.bytes + 128
      local result = action == "snapshot"
        and invoke("buff_operate", { action = action, target = { tab = t } }).data
        or invoke("buff_evaluate", { target = { tab = t }, sequence = 1, source = "hello" }).data
      check(result.outcome == "succeeded" and result.response_error ~= nil, "retention failure lost outcome: " .. action)
      check(s:resolve(result.id, "operation") == operation, "retention failure lost recovery: " .. action)
      s:remove(result.id)
    end
  end)
  sessions.limits.handles, sessions.limits.client = original_handles, original_client
  assert(ok, err)
end)
it("recovers a detached resource operation at the exact handle boundary", function()
  local s = sessions.get(buffer, require("buff.api"))
  local t = s:store("tab", tab, true)
  local operation, observation = {}, {}
  s.client.submit = function()
    return { id = operation, cancel_observation = function() end }
  end
  context.await = function(start)
    local result
    start(function(value) result = value end)
    context.cancel()
    return result
  end
  local original = sessions.limits.handles
  sessions.limits.handles = s.handle_count + 2
  local ok, err = pcall(function()
    local detached = invoke("buff_operate", { action = "observe", target = { tab = t }, kind = "console" }).data
    check(detached.observer_detached == true, "resource cancellation lost unresolved status")
    s.client.operation = function(_, id)
      return { id = id, action = "observe", state = "completed", outcome = "succeeded", value = { observation = observation },
        reconciliation = { views = { { view = {} } } } }
    end
    local completed = invoke("buff_inspect", { kind = "operation", operation = detached.id }).data
    check(s:resolve(completed.value.observation, "observation") == observation, "detached resource reservation lost")
    local repeated = invoke("buff_inspect", { kind = "operation", operation = detached.id }).data
    check(repeated.value.observation == completed.value.observation, "repeated recovery omitted existing resource")
  end)
  sessions.limits.handles = original
  assert(ok, err)
end)
it("keeps current sessions intact when inspecting historical lifecycle operations", function()
  local s = sessions.get(buffer, require("buff.api"))
  local other_buffer = vim.api.nvim_create_buf(false, true)
  local other = sessions.get(other_buffer, require("buff.api"))
  sessions.generation(51)
  s.client.generation = function() return 51 end
  local own = s:store("tab", {}, true)
  local foreign = other:store("tab", {}, true)
  local operation = s:store("operation", {}, true)
  s.client.operation = function(_, id)
    return { id = id, action = "start", state = "completed", outcome = "succeeded", value = { generation = 50, browser = {} } }
  end
  invoke("buff_inspect", { kind = "operation", operation = operation })
  local own_alive, foreign_alive = s.items[own] ~= nil, other.items[foreign] ~= nil
  local own_generation, foreign_generation = s.generation, other.generation
  vim.api.nvim_buf_delete(other_buffer, { force = true })
  check(own_alive and own_generation == 51, "historical operation invalidated querying session")
  check(foreign_alive and foreign_generation == 51, "historical operation invalidated another session")
end)
it("preserves UTF-8 characters across retained result pages", function()
  local s = sessions.get(buffer, require("buff.api"))
  local token = s:store("result", '"é😀x"')
  local first = invoke("buff_inspect", { kind = "result", result = token, limit = 4 })
  check(first.text == '"é' and first.next_offset == 4, "result page split a UTF-8 character")
  local second = invoke("buff_inspect", { kind = "result", result = token, offset = first.next_offset, limit = 4 })
  check(second.text == "😀" and second.next_offset == 8, "result continuation corrupted UTF-8")
  check(not pcall(invoke, "buff_inspect", { kind = "result", result = token, offset = 3 }), "partial UTF-8 offset admitted")
end)
it("translates cached snapshots and forwards view and export requests", function()
  local s = sessions.get(buffer, require("buff.api"))
  local t = s:store("tab", tab, true)
  local view, observation = {}, {}
  local v, o = s:store("view", view, true), s:store("observation", observation, true)
  invoke("buff_inspect", { kind = "snapshot", tab = t })
  check(calls[1].target.tab == tab and calls[1].tab == nil, "cached snapshot target mismatch")
  invoke("buff_view", { kind = "page", command = "open", target = { tab = t } })
  check(calls[2].action == "view" and calls[2].target.tab == tab, "view target mismatch")
  invoke("buff_view", { kind = "page", command = "help", target = { view = v } })
  check(calls[3].command == "help" and calls[3].target.view == view, "view help mismatch")
  invoke("buff_export", { observation = o, path = "/tmp/buff-log" })
  check(calls[4].action == "export" and calls[4].observation == observation, "observation export mismatch")
  invoke("buff_export", { target = { view = v }, path = "/tmp/buff-log" })
  check(calls[5].target.view == view and calls[5].path == "/tmp/buff-log", "view export mismatch")
end)
it("reclaims repeated tab and view lists before exhausting retention", function()
  local s = sessions.get(buffer, require("buff.api"))
  local original = sessions.limits.client
  local ok, err = pcall(function()
    sessions.limits.client = 128 * 1024
    local first, latest, identity
    for index = 1, 12 do
      local kind = index % 2 == 1 and "tabs" or "views"
      local key = kind == "tabs" and "tab" or "view"
      local rows = {}
      for row = 1, 450 do rows[row] = { [key] = key == "tab" and tab or node, title = string.rep("x", 40), index = row } end
      s.client.inspect = function() return { [kind] = rows } end
      latest = invoke("buff_inspect", { kind = kind }).data
      first = first or latest.token
      identity = identity or latest[kind][1][key]
    end
    check(not pcall(s.resolve, s, first, "list"), "repeated reads retained oldest list")
    check(s:resolve(identity, "tab") == tab, "list eviction removed independent identity")
    check(invoke("buff_inspect", { kind = "list_page", token = latest.token, offset = latest.next_offset }).rows[1].index == 201,
      "latest continuation lost after repeated reads")
  end)
  sessions.limits.client = original
  assert(ok, err)
end)
it("traverses retained lists in order through identity expiration and capacity retry", function()
  local s = sessions.get(buffer, require("buff.api"))
  for _, kind in ipairs({ "tabs", "views" }) do
    local key = kind == "tabs" and "tab" or "view"
    local rows = {}
    for index = 1, 450 do rows[index] = { [key] = {}, index = index, title = "row" .. index } end
    s.client.inspect = function() return { [kind] = rows } end
    local first = invoke("buff_inspect", { kind = kind }).data
    local page, ordered, stable, seen = first, true, true, {}
    local count = 0
    while page do
      for _, row in ipairs(page[kind] or page.rows) do
        count = count + 1
        ordered = ordered and row.index == count
        seen[row.index] = (seen[row.index] or 0) + 1
      end
      stable = stable and page.revision == first.revision and page.total == 450
      if not page.next_offset then break end
      page = invoke("buff_inspect", { kind = "list_page", token = first.token, offset = page.next_offset })
    end
    local unique = count == 450
    for index = 1, 450 do unique = unique and seen[index] == 1 end
    check(ordered, kind .. " traversal changed order")
    check(unique, kind .. " traversal omitted or duplicated rows")
    check(stable, kind .. " traversal changed revision or total")
    local expired = first[kind][1][key]
    s.items[expired].created = -1000
    local recovered = invoke("buff_inspect", { kind = "list_page", token = first.token, offset = 1, limit = 1 })
    check(s.items[expired] == nil and s:resolve(recovered.rows[1][key], key) == rows[1][key], "retained list did not regenerate expired identity")
    rows[201][key] = {}
    local pending = rows[201]
    first = invoke("buff_inspect", { kind = kind }).data
    local original = sessions.limits.handles
    sessions.limits.handles = s.handle_count
    local request = { kind = "list_page", token = first.token, offset = 201, limit = 1 }
    local ok, err = pcall(invoke, "buff_inspect", request)
    local retained = s.items[first.token] ~= nil
    s:remove(recovered.rows[1][key])
    local retry_ok, retried = pcall(invoke, "buff_inspect", request)
    sessions.limits.handles = original
    check(not ok and tostring(err):find("handle limit reached", 1, true) ~= nil, "late page did not report handle exhaustion")
    check(retained, "failed late page removed continuation")
    check(retry_ok and retried.token == first.token and retried.rows[1].index == 201
      and s:resolve(retried.rows[1][key], key) == pending[key], "same continuation retry failed after freeing capacity")
  end
end)
it("rejects aggregate oversized rows after bounding individual fields", function()
  local s = sessions.get(buffer, require("buff.api"))
  for _, kind in ipairs({ "tabs", "views" }) do
    local key = kind == "tabs" and "tab" or "view"
    local row = { [key] = {} }
    for index = 1, 12 do row["field" .. index] = string.rep("x", 16000) end
    s.client.inspect = function() return { [kind] = { row } } end
    local ok, err = pcall(invoke, "buff_inspect", { kind = kind })
    check(not ok and tostring(err):find("row exceeds response limit", 1, true) ~= nil, "aggregate oversized row was not rejected")
    local bounded = sessions.bound_row(row)
    local shortened = true
    for index = 1, 12 do shortened = shortened and #bounded["field" .. index] <= 8192 end
    check(shortened and #bounded.truncation == 12, "individual oversized fields were not bounded")
  end
end)
it("retains immutable bounded tab and view collections with oversized UTF-8 fields", function()
  local s = sessions.get(buffer, require("buff.api"))
  for _, kind in ipairs({ "tabs", "views" }) do
    local key = kind == "tabs" and "tab" or "view"
    local rows = {}
    for index = 1, 24 do rows[index] = { [key] = {}, title = string.rep('é😀"', 2000), index = index } end
    s.client.inspect = function() return { [kind] = rows, revision = 17 } end
    local output = tools.call("buff_inspect", { kind = kind }, context)
    local first = vim.json.decode(output).data
    check(#output <= 65536 and first.total == 24, "list response exceeds bound or loses total")
    check(first.next_offset ~= nil and first.revision ~= nil, "list continuation missing")
    check(first[kind][1].truncation[1].original_bytes == #rows[1].title, "field truncation metadata missing")
    check(s:resolve(first[kind][1][key], key) == rows[1][key], "list identity changed")
    local expected = rows[first.next_offset][key]
    rows[first.next_offset].title = "changed"
    rows[first.next_offset][key] = {}
    rows[25] = { [key] = {}, title = "new" }
    local next_page = invoke("buff_inspect", { kind = "list_page", token = first.token, offset = first.next_offset })
    check(next_page.total == 24 and next_page.revision == first.revision, "list changed between pages")
    check(next_page.rows[1].title ~= "changed", "retained field mutated")
    check(s:resolve(next_page.rows[1][key], key) == expected, "retained identity mutated")
    check(#vim.json.encode(next_page) <= 65536, "continued list response oversized")
  end
end)
it("consumes failed and unknown evaluation sequences before admitting intentional repeats", function()
  local s = sessions.get(buffer, require("buff.api"))
  local token = s:store("tab", tab, true)
  for index, outcome in ipairs({ "failed", "unknown" }) do
    s.client.submit = function(_, request, callback)
      calls[#calls + 1] = request
      callback({ id = {}, action = "evaluate", outcome = outcome })
      return { id = {}, cancel_observation = function() end }
    end
    local input = { target = { tab = token }, sequence = index, source = "throw 1" }
    check(invoke("buff_evaluate", input).data.outcome == outcome, "evaluation outcome changed")
    check(not pcall(invoke, "buff_evaluate", input), "failed or uncertain sequence reused")
    check(#calls == index, "duplicate evaluation dispatched")
  end
  check(s.last_sequence == 2, "higher intentional sequence not consumed")
end)
it("removes observation tokens only after successful unsubscribe", function()
  local s = sessions.get(buffer, require("buff.api"))
  local token = s:store("observation", {}, true)
  invoke("buff_operate", { action = "unobserve", observation = token })
  check(s.items[token] == nil, "unsubscribe retained observation handle")
end)
it("invalidates tokens on stopped generation before decoding a retained target", function()
  local s = sessions.get(buffer, require("buff.api"))
  local generation = 31
  s.client.generation = function() return generation end
  local old = invoke("buff_inspect", { kind = "status" }).data
  local token = s:store("result", "old")
  s:sequence(5)
  generation = 32
  s.client.inspect = function() return { state = "stopped", generation = generation } end
  local stopped = invoke("buff_inspect", { kind = "status" }).data
  check(stopped.state == "stopped" and stopped.browser == nil, "stopped status changed")
  check(s.items[old.tab] == nil and s.items[token] == nil, "stop retained tokens without browser identity")
  check(not pcall(s.sequence, s, 5), "stop reset evaluation sequence")
  check(not pcall(invoke, "buff_operate", { action = "close_tab", target = { tab = old.tab } }), "old target survived stop")
end)
it("allows targetless stop to reach the validating Buff API", function()
  invoke("buff_operate", { action = "stop" })
  check(calls[1].action == "stop" and calls[1].target == nil, "startup stop target fabricated")
end)
it("preserves truncated snapshot metadata through cached and submitted retained pages", function()
  local s = sessions.get(buffer, require("buff.api"))
  local t = s:store("tab", tab, true)
  for _, source in ipairs({ "cached", "submitted" }) do
    for _, truncated in ipairs({ true, false }) do
      local snapshot = { rows = {}, browser = browser, tab = tab, document = document, revision = 73 }
      if truncated then snapshot.truncated, snapshot.limit, snapshot.bytes = true, 1048576, 1049000 end
      s.client.inspect = function() return snapshot end
      s.client.submit = function(_, request, callback)
        callback({ id = {}, action = request.action, state = "completed", outcome = "succeeded", value = snapshot })
        return { id = {}, cancel_observation = function() end }
      end
      local first = source == "cached" and invoke("buff_inspect", { kind = "snapshot", tab = t }).data
        or invoke("buff_operate", { action = "snapshot", target = { tab = t } }).data.value
      local retained = invoke("buff_inspect", { kind = "page", snapshot = first.token })
      for index, page in ipairs({ first, retained }) do
        local label = source .. " page " .. index
        if truncated then
          check(page.truncated == true, label .. " lost snapshot truncation")
          check(page.limit == 1048576, label .. " lost snapshot limit")
          check(page.bytes == 1049000, label .. " lost snapshot bytes")
          check(#page.rows == 0 and page.total == 0, label .. " changed empty truncated snapshot")
        else
          check(page.truncated == nil and page.limit == nil and page.bytes == nil, label .. " invented empty snapshot truncation")
        end
      end
    end
  end
end)
it("omits expired generation values from late completion and historical inspection", function()
  local s = sessions.get(buffer, require("buff.api"))
  local generation = 1
  s.client.generation = function() return generation end
  local identity = {}
  local record = { id = identity, action = "snapshot", state = "completed", outcome = "succeeded",
    resource_generation = 1, value = { browser = browser, tab = tab, document = document, rows = { { node = node } } },
    reconciliation = { state = "completed", views = { { view = {}, tab = tab, stale = true } } } }
  s.client.submit = function(_, _, callback)
    generation = 2
    sessions.generation(generation)
    callback(record)
    return { id = identity, cancel_observation = function() end }
  end
  s.client.operation = function(_, id) assert(id == identity, "foreign operation identity"); return record end
  local result = invoke("buff_operate", { action = "start" }).data
  check(s:resolve(result.id, "operation") == identity, "expired completion changed operation identity")
  check(result.resources_expired == true and result.value == nil, "late completion exposed obsolete resource value")
  local retained = invoke("buff_inspect", { kind = "operation", operation = result.id }).data
  check(retained.resources_expired == true and retained.value == nil, "historical inspection exposed obsolete value")
  check(retained.outcome == "succeeded" and retained.resource_generation == 1, "expired resources changed operation history")
  check(retained.id == result.id, "historical response changed operation token")
  check(retained.reconciliation.state == "completed" and #retained.reconciliation.views == 0, "expired reconciliation published resources")
  local resources = false
  for _, item in pairs(s.items) do if item.kind ~= "operation" then resources = true end end
  check(not resources, "obsolete completion recreated resource retention")
  check(record.value.tab == tab and record.resources_expired == nil, "conversion mutated Buff history")
end)

it("accepts canonical resources and deprecated aliases without changing API requests", function()
  local s = sessions.get(buffer, require("buff.api"))
  local t = s:store("tab", tab, true)
  local o = s:store("observation", {}, true)
  local n = s:store("node", node, true)
  local d = s:store("document", document, true)
  for _, canonical in ipairs({ false, true }) do
    local snapshot = { kind = "snapshot" }
    if canonical then snapshot.target = { tab = t } else snapshot.tab = t end
    invoke("buff_inspect", snapshot)
    check(calls[#calls].target.tab == tab, "snapshot target changed")
    local event = { kind = "events" }
    if canonical then event.target = { observation = o } else event.observation = o end
    invoke("buff_inspect", event)
    check(calls[#calls].observation == s:resolve(o, "observation") and calls[#calls].target == nil, "event API changed")
    local control = { action = "set_control", target = { tab = t, document = d, node = n }, value = false }
    control[canonical and "control_kind" or "kind"] = "checkbox"
    invoke("buff_operate", control)
    check(calls[#calls].kind == "checkbox" and calls[#calls].control_kind == nil, "control alias leaked")
    local log = { action = "observe", target = { tab = t } }
    log[canonical and "log_kind" or "kind"] = "console"
    invoke("buff_operate", log)
    check(calls[#calls].kind == "console" and calls[#calls].log_kind == nil, "log alias leaked")
    local export = { path = "unused" }
    if canonical then export.target = { observation = o } else export.observation = o end
    invoke("buff_export", export)
    check(calls[#calls].observation == s:resolve(o, "observation") and calls[#calls].target == nil, "export API changed")
  end
  check(not pcall(tools.validate, "buff_inspect", { kind = "snapshot", tab = t, target = { tab = t } }), "ambiguous resource accepted")
  check(not pcall(tools.validate, "buff_operate", { action = "observe", target = { tab = t }, kind = "console", log_kind = "console" }), "ambiguous kind accepted")
end)
it("preserves operation lookup and unsubscribe through both resource forms", function()
  local s = sessions.get(buffer, require("buff.api"))
  local id = {}
  s.client.operation = function(_, identity)
    check(identity == id, "operation identity changed")
    return { id = id, action = "start", outcome = "succeeded" }
  end
  local operation = s:store("operation", id, true)
  for _, canonical in ipairs({ false, true }) do
    local input = { kind = "operation" }
    if canonical then input.target = { operation = operation } else input.operation = operation end
    check(invoke("buff_inspect", input).data.id == operation, "operation response changed")
    local identity = {}
    local observation = s:store("observation", identity, true)
    local unobserve = { action = "unobserve" }
    if canonical then unobserve.target = { observation = observation } else unobserve.observation = observation end
    invoke("buff_operate", unobserve)
    check(calls[#calls].observation == identity and calls[#calls].target == nil, "unsubscribe API changed")
    check(s.items[observation] == nil, "unsubscribe retained resource")
  end
end)
it("publishes canonical rows and cursors for initial lists and changing event pages", function()
  local s = sessions.get(buffer, require("buff.api"))
  for _, kind in ipairs({ "tabs", "views" }) do
    s.client.inspect = function() return { [kind] = { { title = "one" } } } end
    local page = invoke("buff_inspect", { kind = kind }).data
    check(page.rows[1].title == "one" and page[kind][1].title == "one", "initial list rows changed")
    check(page.cursor == nil and page.next_offset == nil, "terminal list invented continuation")
  end
  local observation = s:store("observation", {}, true)
  s.client.inspect = function() return { events = { { sequence = 5 }, { sequence = 9 } } } end
  for _, canonical in ipairs({ false, true }) do
    local input = { kind = "events", limit = 1 }
    if canonical then input.target = { observation = observation } else input.observation = observation end
    local page = invoke("buff_inspect", input).data
    check(page.rows[1].sequence == 5 and page.events[1].sequence == 5, "event rows changed")
    check(page.cursor == 9 and page.next_offset == 9, "event cursor lost sequence units")
  end
end)
it("allocates evaluation sequences across failures and explicit high-water marks without retries", function()
  local s = sessions.get(buffer, require("buff.api"))
  local t = s:store("tab", tab, true)
  for index, outcome in ipairs({ "failed", "unknown", "succeeded" }) do
    s.client.submit = function(_, request, callback)
      calls[#calls + 1] = request
      callback({ id = {}, action = "evaluate", outcome = outcome })
      return { id = {}, cancel_observation = function() end }
    end
    check(invoke("buff_evaluate", { target = { tab = t }, source = "x" }).data.outcome == outcome, "outcome changed")
    check(#calls == index and calls[index].sequence == index, "evaluation retried or sequence not allocated")
  end
  invoke("buff_evaluate", { target = { tab = t }, source = "x", sequence = 10 })
  invoke("buff_evaluate", { target = { tab = t }, source = "x" })
  check(calls[5].sequence == 11, "explicit high-water mark ignored")
  check(not pcall(invoke, "buff_evaluate", { target = { tab = t }, source = "x", sequence = 10 }), "replay admitted")
end)
it("exposes uniform retained page data while preserving legacy fields", function()
  local s = sessions.get(buffer, require("buff.api"))
  for _, kind in ipairs({ "list", "snapshot" }) do
    local token = s:store(kind, { rows = { { text = "a" }, { text = "b" } } })
    for _, canonical in ipairs({ false, true }) do
      local key = kind == "list" and "token" or "snapshot"
      local input = { kind = kind == "list" and "list_page" or "page", limit = 1 }
      if canonical then input.target = { [key] = token } else input[key] = token end
      local page = invoke("buff_inspect", input)
      check(page.data.rows[1].text == "a" and page.rows[1].text == "a", "page rows changed")
      check(page.data.next_offset == 2 and page.data.cursor == 2, "page continuation changed")
    end
  end
  local token = s:store("result", "abcdef")
  for _, canonical in ipairs({ false, true }) do
    local input = { kind = "result", limit = 2 }
    if canonical then input.target = { result = token } else input.result = token end
    local page = invoke("buff_inspect", input)
    check(page.data.rows[1] == "ab" and page.text == "ab", "result rows changed")
    check(page.data.cursor == 3 and page.data.next_offset == 3, "result continuation changed")
  end
end)
local function begin_async(name, input)
  local call = { cancels = {}, finished = false, cancelled = false }
  local thread
  local async = { bufnr = buffer, cancelled = function() return call.cancelled end,
    on_cancel = function(fn) if call.cancelled then fn() else call.cancels[#call.cancels + 1] = fn end end,
    await = function(start)
      local resolved = false
      start(function(...)
        if resolved then return end
        resolved = true
        local values = { ... }
        vim.schedule(function() coroutine.resume(thread, unpack(values)) end)
      end)
      local value = coroutine.yield()
      call.cancels = {}
      return value
    end }
  thread = coroutine.create(function()
    call.ok, call.result = pcall(tools.call, name, input, async)
    call.finished = true
  end)
  call.cancel = function()
    call.cancelled = true
    for _, fn in ipairs(call.cancels) do fn() end
  end
  coroutine.resume(thread)
  call.wait = function()
    assert(vim.wait(10000, function() return call.finished end, 5), "async tool deadline")
    assert(call.ok, call.result)
    return vim.json.decode(call.result)
  end
  return call
end
local function scripted_evaluations(values)
  local s = sessions.get(buffer, require("buff.api"))
  local submitted = {}
  s.client.submit = function(_, request, callback)
    submitted[#submitted + 1] = vim.deepcopy(request)
    local value = values[math.min(#submitted, #values)]
    local id = {}
    if type(value) == "table" then callback(vim.tbl_extend("force", { id = id, action = "evaluate", state = "completed" }, value))
    else callback({ id = id, action = "evaluate", state = "completed", outcome = "succeeded", value = { result = value } }) end
    return { id = id, cancel_observation = function() end }
  end
  return s, submitted
end
it("waits delay_ms before dispatch and dispatches nothing when cancelled during the delay", function()
  local tab = invoke("buff_inspect", { kind = "status" }).data.tab
  local _, submitted = scripted_evaluations({ 1 })
  local started = vim.uv.hrtime()
  local call = begin_async("buff_evaluate", { target = { tab = tab }, source = "x", delay_ms = 150 })
  check(#submitted == 0, "delay dispatched immediately")
  local data = call.wait().data
  local elapsed = (vim.uv.hrtime() - started) / 1e6
  check(elapsed >= 140 and #submitted == 1, "delay not respected before dispatch: " .. elapsed .. "ms, " .. #submitted .. " submissions")
  check(data.value.text == "1", "delayed evaluation result changed")
  check(submitted[1].delay_ms == nil and submitted[1].poll_ms == nil and submitted[1].text_limit == nil, "adapter fields sent to Buff")
  local cancelled = begin_async("buff_evaluate", { target = { tab = tab }, source = "x", delay_ms = 5000 })
  check(#cancelled.cancels == 1, "delay did not register a cancel handler")
  cancelled.cancel()
  local result = cancelled.wait().data
  check(result.outcome == "cancelled" and #submitted == 1, "cancelled delay dispatched")
end)
it("polls with fresh sequences until a truthy value, a failure, or the deadline", function()
  local tab = invoke("buff_inspect", { kind = "status" }).data.tab
  local s, submitted = scripted_evaluations({ false, vim.NIL, 0, "", "ready" })
  local data = begin_async("buff_evaluate", { target = { tab = tab }, source = "x", poll_ms = 10000 }).wait().data
  check(data.attempts == 5 and data.value.text == '"ready"', "poll did not stop at the first truthy value")
  check(data.poll_timed_out == false, "successful poll reported time-out")
  local sequences = {}
  for index, request in ipairs(submitted) do sequences[index] = request.sequence end
  check(vim.deep_equal(sequences, { 1, 2, 3, 4, 5 }), "poll reused or skipped sequences: " .. vim.inspect(sequences))
  local retained = 0
  for _, item in pairs(s.items) do if item.kind == "result" then retained = retained + 1 end end
  check(retained == 1, "intermediate poll results retained")
  local _, failing = scripted_evaluations({ false, { outcome = "unknown", effect = "unknown", error = { code = "deadline" } }, "late" })
  local failed = begin_async("buff_evaluate", { target = { tab = tab }, source = "x", poll_ms = 10000 }).wait().data
  check(failed.attempts == 2 and failed.outcome == "unknown" and #failing == 2, "poll continued after an uncertain outcome")
  local _, slow = scripted_evaluations({ false })
  local timed = begin_async("buff_evaluate", { target = { tab = tab }, source = "x", poll_ms = 1200 }).wait().data
  check(timed.poll_timed_out == true and timed.attempts == #slow and #slow >= 2 and #slow <= 4, "poll deadline not enforced")
end)
it("keeps earlier operation tokens through a long poll and stops polling on cancel", function()
  local tab = invoke("buff_inspect", { kind = "status" }).data.tab
  local s = sessions.get(buffer, require("buff.api"))
  local earlier = s:store("operation", {}, true)
  for _ = 1, 126 do s:store("operation", {}, true) end
  local _, submitted = scripted_evaluations({ false, false, false, "done" })
  begin_async("buff_evaluate", { target = { tab = tab }, source = "x", poll_ms = 10000 }).wait()
  check(s.items[earlier] ~= nil, "poll attempts evicted an earlier operation token")
  local _, waiting = scripted_evaluations({ false })
  local call = begin_async("buff_evaluate", { target = { tab = tab }, source = "x", poll_ms = 60000 })
  assert(vim.wait(2000, function() return #waiting == 1 and #call.cancels == 1 end, 5), "poll did not wait between attempts")
  call.cancel()
  local data = call.wait().data
  vim.wait(700)
  check(data.outcome == "cancelled" and data.attempts == 1 and #waiting == 1, "cancel during poll wait resubmitted")
  check(#submitted == 4, "poll submitted extra attempts")
end)
it("stops on cancellation before the wait and on a detached poll attempt", function()
  local tab = invoke("buff_inspect", { kind = "status" }).data.tab
  local _, submitted = scripted_evaluations({ 1 })
  local ctx = { bufnr = buffer, cancelled = function() return true end,
    on_cancel = function(fn) fn() end, await = function(start) local v; start(function(x) v = x end); return v end }
  local zero = vim.json.decode(tools.call("buff_evaluate", { target = { tab = tab }, source = "x" , delay_ms = 0 }, ctx)).data
  local delayed = vim.json.decode(tools.call("buff_evaluate", { target = { tab = tab }, source = "x", delay_ms = 50 }, ctx)).data
  check(zero.outcome == "cancelled" and delayed.outcome == "cancelled" and #submitted == 0, "cancelled run dispatched")
  local _, detached = scripted_evaluations({ false, { state = "observer_detached", outcome = "unresolved", effect = "unresolved", observer_detached = true } })
  local data = begin_async("buff_evaluate", { target = { tab = tab }, source = "x", poll_ms = 10000 }).wait().data
  check(data.attempts == 2 and data.outcome == "unresolved" and #detached == 2, "poll continued after a detached attempt")
  local s = sessions.get(buffer, require("buff.api"))
  local high = s.last_sequence
  local _, stale = scripted_evaluations({ 1 })
  local started = vim.uv.hrtime()
  local stale_call = begin_async("buff_evaluate", { target = { tab = tab }, source = "x", delay_ms = 5000, sequence = high })
  assert(vim.wait(6000, function() return stale_call.finished end, 5), "stale call deadline")
  check(not stale_call.ok and tostring(stale_call.result):find("strictly increasing", 1, true) ~= nil
    and (vim.uv.hrtime() - started) / 1e6 < 1000 and #stale == 0, "stale sequence waited for its delay")
end)
it("inlines a result at exactly the escaped byte limit and not one byte past it", function()
  local tab = invoke("buff_inspect", { kind = "status" }).data.tab
  local exact = string.rep("a", sessions.limits.inline - 6)
  local past = string.rep("a", sessions.limits.inline - 5)
  scripted_evaluations({ exact, past })
  local first = invoke("buff_evaluate", { target = { tab = tab }, source = "x" }).data.value
  local second = invoke("buff_evaluate", { target = { tab = tab }, source = "x" }).data.value
  check(#vim.json.encode(vim.json.encode(exact)) == sessions.limits.inline and first.text == vim.json.encode(exact), "result at the limit not inline")
  check(second.text == nil, "result past the limit inline")
end)
it("rejects poll_ms combined with an explicit sequence before dispatch", function()
  local ok, err = pcall(tools.validate, "buff_evaluate", { target = { tab = "t" }, source = "x", poll_ms = 10, sequence = 3 })
  check(not ok and err == "straps-buff: buff_evaluate: poll_ms cannot be combined with sequence; polling allocates a new sequence per attempt",
    "poll and sequence accepted: " .. tostring(err))
end)
it("reads page state through a fixed adapter evaluation with a sequence", function()
  local tab = invoke("buff_inspect", { kind = "status" }).data.tab
  local _, submitted = scripted_evaluations({ { outcome = "succeeded", value = { result = { url = "u", title = "t", text = "body", groups = {} } } } })
  local data = begin_async("buff_page_state", { target = { tab = tab }, text_limit = 150, delay_ms = 1 }).wait().data
  check(#submitted == 1 and submitted[1].action == "evaluate" and submitted[1].sequence == 1, "page state did not submit a sequenced evaluation")
  check(submitted[1].source:find("const limit = 150;", 1, true) ~= nil, "text_limit not applied to the fixed source")
  check(submitted[1].text_limit == nil and submitted[1].delay_ms == nil, "page state fields sent to Buff")
  check(vim.json.decode(data.value.text).title == "t", "page state not returned inline")
  check(not pcall(tools.validate, "buff_page_state", { target = { tab = tab }, source = "alert(1)" }), "page state accepted caller source")
end)
it("reports incompatible dependencies and registry collisions", function()
  local plugin = require("straps-buff")
  plugin.setup()
  package.loaded["buff.api"].version = function() return 2 end
  check(not pcall(plugin.setup), "incompatible API accepted")
  package.loaded["buff.api"].version = function() return 1 end
  local spec = registry.get("tool.buff_operate")
  registry.define(spec, { scope = "global" })
  check(not pcall(plugin.setup), "collision silently overwritten")
end)
