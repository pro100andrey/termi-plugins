-- Swarm: the person gives a goal, a leader divides it and gives out tasks,
-- workers do them in worktrees of their own, a verifier may look at each
-- result. The agents speak to the plugin with `termi plugin tell swarm …`.
--
-- The rules are in rules.lua, what the agents say is taken in commands.lua,
-- what they are told is in words.lua and the panel is view.lua; none of those
-- asks `host` for anything. Here is the rest: the events and actions of
-- termi, and `pump`, which does what the rules say is next.
local board = require("board")
local rules = require("rules")
local commands = require("commands")
local words = require("words")
local view = require("view")

local store, ui = host.storage, host.ui

local s = store.get("swarm") -- the swarm there is, or was
if s and not s.who then s = nil end -- of a version before the models
local timer
-- the members whose start this copy of the plugin waits for
local starting = {}

local function config()
  return {one_by_one = host.settings.get("mode") == "one_by_one",
    workers = host.settings.get("workers"),
    minutes = host.settings.get("minutes"),
    starts = host.settings.get("starts"),
    turns = host.settings.get("turns")}
end

local function running() return s ~= nil and s.status == "running" end

local function save()
  if s and not pcall(store.set, "swarm", s) then
    -- the store is full: the older half of the board goes
    for _ = 1, #s.posts // 2 do table.remove(s.posts, 1) end
    s.older = true
    store.set("swarm", s)
  end
end

-- --------------------------------------------------------------- the pump --

local pump

local function arm()
  if timer then host.cancel(timer) end
  timer = nil
  local wait = s and rules.due(s, config(), host.time())
  if wait then
    -- a timer takes from a second to 30 days
    timer = host.after(math.min(math.max(1, wait), 86400), function()
      timer = nil
      pump()
    end)
  end
end

local function changed()
  save()
  ui.redraw()
end

local function pane_of(name)
  local m = rules.member(s, name)
  return m and m.status == "here" and m.pane or nil
end

-- where the pane of a new member goes: the leader has a tab of its own, the
-- others stand beside it where there is room
local function start(m, cfg)
  local of, items = s, m.flight.items
  local text, rest = words.first(s, cfg, m, items)
  for _, item in ipairs(rest) do m.inbox[#m.inbox + 1] = item end
  for _ = 1, #rest do table.remove(items) end
  local t = m.task and rules.task(s, m.task)
  local ask = {agent = m.agent, model = m.model, words = text, label = m.name,
    tag = rules.tag(s, m), cwd = s.cwd, session = s.session, where = "tab"}
  if m.role ~= "leader" then
    ask.pane = pane_of("leader")
    ask.where = m.role == "verifier" and "below" or "right"
    for _, other in ipairs(s.members) do
      if m.role == "worker" and other ~= m and other.role == "worker"
        and other.status == "here" then
        ask.pane, ask.where = other.pane, "below"
      end
    end
  end
  if t then
    ask.worktree = {branch = "swarm/" .. s.n .. "-" .. t.name
      .. (t.try and "-" .. t.try or "")}
  end
  starting[m] = true
  local ok, made = pcall(host.call, "agent.start", ask)
  if not ok and ask.session and tostring(made):find("not_found: ", 1, true) then
    ask.session = nil -- it was closed: the agent gets one of its own
    ok, made = pcall(host.call, "agent.start", ask)
  end
  starting[m] = nil
  -- another swarm may have taken its place meanwhile
  if of ~= s then
    if ok then pcall(host.call, "pane.close", {pane = made.pane}) end
  elseif ok then
    rules.started(s, config(), m, made, host.time())
  else
    rules.start_failed(s, m, tostring(made), host.time())
  end
end

local function send(m)
  local of, flight = s, m.flight
  local text, rest = words.message(s, m, flight.items)
  for _, item in ipairs(rest) do m.inbox[#m.inbox + 1] = item end
  for _ = 1, #rest do table.remove(flight.items) end
  local ok, sent = pcall(host.call, "agent.send",
    {pane = m.pane, text = text})
  if of ~= s or m.flight ~= flight then return end
  if ok then
    flight.id, m.refused = sent.id, nil
  else
    print("agent.send to " .. m.name .. ": " .. tostring(sent))
    rules.send_failed(s, m, host.time())
  end
end

local function perform(action, cfg)
  local m = rules.take(s, action, host.time())
  if action.kind == "notice" then
    local n = action.notice
    pcall(ui.notice, {title = n.title, body = n.body,
      tone = n.waits and "waits" or "plain",
      action = n.question and "answer" or nil})
  elseif action.kind == "close" then
    -- its worktree and its branch stay: the plugin removes neither
    pcall(host.call, "pane.close", {pane = m.pane})
  elseif action.kind == "start" then
    save()
    start(m, cfg)
  else
    save()
    send(m)
  end
end

-- does what the rules say is next until there is nothing. `take` marks the
-- state before anything is waited for, so that two of these running at once
-- do nothing twice
function pump()
  if not s then return end
  while true do
    local cfg = config()
    rules.watch(s, cfg, host.time())
    local action = rules.next(s, cfg, host.time())
    if not action then break end
    perform(action, cfg)
  end
  arm()
  changed()
end

-- ------------------------------------------------- what the person presses --

local act = {start = "start", stop = "stop"}

function act.look(worktree) ui.diff{worktree = worktree} end

function act.show(pane) ui.show{pane = pane} end

function act.answer(id, choice)
  local q = s and board.find(s, id)
  if not q or q.answered then return end
  if not choice then
    local rows = {}
    for i, answer in ipairs(q.answers) do
      rows[i] = {id = answer, title = answer}
    end
    choice = ui.pick{title = board.clean(q.text, 80), rows = rows}
    if not choice then return end
  end
  rules.answer(s, id, choice, host.time())
  pump()
end

-- what the person writes goes to the leader, or with `@name` to that one
function act.say(text)
  if not running() then return end
  local to, rest = text:match("^@([%w-]+)%s+(.*)$")
  local names, known = commands.names(s)
  if to and (to == "you" or not known[to]) then
    ui.notice{title = "There is nobody called " .. to,
      body = "There are " .. table.concat(names, ", ", 2)}
    return
  end
  text = board.clean(rest or text)
  if text == "" then return end
  rules.post(s, {from = "you", to = {to or "leader"}, text = text},
    host.time())
  pump()
end

function act.again(name)
  local m = s and rules.member(s, name)
  if m and running() then
    rules.again(s, m)
    pump()
  end
end

function act.send(name)
  local answer = ui.form{title = "Write to " .. name, submit = "Send",
    fields = {{key = "text", type = "text", title = "Message"}}}
  if answer then act.say("@" .. name .. " " .. answer.values.text) end
end

ui.panel(function()
  return view.panel(s, config(), host.time(), act)
end)

-- the agents there are here, as the choices of the form
local function choices()
  local all = {}
  for _, a in ipairs(host.call("agent.plan", {}).agents) do
    if a.found and a.words then
      all[#all + 1] = {value = a.id, title = a.title}
    end
  end
  if not all[1] then error("no coding agent was found here", 0) end
  return all
end

local function kept(choice, agents)
  for _, a in ipairs(agents) do
    if a.value == choice then return choice end
  end
  return agents[1].value
end

-- what would stop a swarm from working, before anything is started
local function check(given)
  for _, who in pairs(given.who) do
    local plan = host.call("agent.plan", {agent = who.agent,
      model = who.model, cwd = given.cwd,
      worktree = {branch = "swarm/check"}})
    for _, fault in ipairs(plan.faults) do
      if fault.code ~= "branch_exists" and fault.code ~= "folder_exists" then
        error(fault.message, 0)
      end
    end
  end
end

-- who the form asks for, in its order; `none`: it may be left out
local ROLES = {
  {key = "leader", title = "Leader"},
  {key = "worker", title = "Workers"},
  {key = "verifier", title = "Verifier", none = "None"},
}

host.on("action.start", function(at)
  if running() then
    error("a swarm is running: stop it first", 0)
  end
  if not at.cwd then
    error("start it from a pane that is in the repository", 0)
  end
  local agents = choices()
  local fields = {{key = "goal", type = "text", title = "Goal", lines = 4}}
  local last = store.get("last") or {}
  for _, role in ipairs(ROLES) do
    local before = last[role.key] or {}
    local from = agents
    if role.none then
      from = {{value = "", title = role.none}, table.unpack(agents)}
    end
    local agent = kept(before.agent, from)
    fields[#fields + 1] = {key = role.key, type = "choice",
      title = role.title, choices = from, value = agent}
    fields[#fields + 1] = {key = role.key .. "_model", type = "model",
      title = "Model", agent = role.key,
      value = agent == before.agent and before.model or ""}
  end
  local answer = ui.form{title = "Start a swarm", submit = "Start",
    fields = fields}
  if not answer then return end
  local v = answer.values
  local goal = board.clean(v.goal, 2000)
  if goal == "" then error("a swarm needs a goal", 0) end
  local given = {goal = goal, who = {}, cwd = at.cwd, session = at.session}
  for _, role in ipairs(ROLES) do
    local agent, model = v[role.key], v[role.key .. "_model"]
    if agent ~= "" then
      given.who[role.key] = {agent = agent, model = model ~= "" and model
        or nil}
    end
  end
  check(given)
  store.set("last", given.who)
  if running() then error("a swarm is running: stop it first", 0) end
  given.n = (store.get("count") or 0) + 1
  given.now = host.time()
  store.set("count", given.n)
  s = rules.new(given)
  pump()
end)

host.on("action.stop", function()
  if not running() then error("no swarm is running", 0) end
  local choice = ui.pick{title = "Stop the swarm", rows = {
    {id = "keep", title = "Let the agents go on",
      detail = "Their panes stay; nothing more is sent to them"},
    {id = "close", title = "Close the agents",
      detail = "Their worktrees and branches stay as they are"},
  }}
  if not choice or not running() then return end
  s.ended = host.time()
  rules.stop(s, choice == "close")
  pump()
end)

host.on("action.answer", function()
  local open = s and board.open_questions(s) or {}
  if not open[1] then error("nothing waits for your answer", 0) end
  act.answer(open[1].id)
end)

host.on("setting", function() pump() end)

-- --------------------------------------------------- what the agents say --

host.on("told", function(told)
  local m = s and rules.by_pane(s, told.pane, told.tag)
  if not m then return "No swarm here has you as a member." end
  if not running() then
    return "The swarm was stopped: nothing more is taken."
  end
  local reply = commands.take(s, config(), m, told.data, host.time())
  pump()
  return reply
end)

-- ------------------------------------------------- what happens to them --

local function member_of(event)
  return s and rules.by_pane(s, event.pane, (event.data or {}).tag)
end

-- the turn of what `m` was given came to its end
local function ended(m)
  m.flight = nil
  if running() then rules.ended(s, config(), m, host.time()) end
end

-- an agent said its state, or a turn of it ended. Of what it was started with
-- the turn count tells the end; of a message `agent.message` does, as a turn
-- the person began may come between
local function stated(m, turn, state)
  if turn < m.turn then rules.restarted(s, m) end
  if state then m.state = state end
  if state == "working" then m.failed = nil end -- the person put it right
  if turn > m.turn then
    m.turn = turn
    if m.flight and m.flight.kind == "first" then
      if state == "error" then rules.failed(s, m) else ended(m) end
    end
  end
end

host.on("pane.program_status_changed", function(event)
  local m, data = member_of(event), event.data
  if not m or data.id ~= "" or not data.turn then return end
  stated(m, data.turn, data.state)
  pump()
end)

host.on("agent.message", function(event)
  local m, data = member_of(event), event.data
  local flight = m and m.flight
  if not flight or flight.kind ~= "send"
    or flight.id and flight.id ~= data.id then
    return
  end
  if data.state == "done" then
    m.turn = math.max(m.turn, data.turn or 0)
    if data.why == "error" then rules.failed(s, m) else ended(m) end
  elseif data.state == "not_taken" then
    board.notice(s, m.name .. " did not take a message",
      "Look at its pane: the words may stand there unsent.")
  elseif data.state == "dropped" then
    if data.why == "ended" then
      rules.gone(s, m, host.time())
    else
      m.flight = nil -- the person took it back
    end
  else
    return
  end
  pump()
end)

host.on("pane.restored", function(event)
  local m = member_of(event)
  if not m or m.status ~= "here" then return end
  if event.data.how == "resume" then
    rules.restarted(s, m)
  else
    rules.gone(s, m, host.time())
  end
  pump()
end)

local function closed(event)
  local m = member_of(event)
  if not m or m.status ~= "here" then return end
  rules.gone(s, m, host.time())
  pump()
end

host.on("pane.exited", closed)
host.on("pane.closed", closed)

-- what became of the members while nothing heard of them: the plugin was off,
-- or the server restarted. termi starts no plugin before the panes of a
-- restarted server are back, so a pane that is missing is gone.
local function reconcile()
  if not running() then return end
  local of = s
  local panes, agents = {}, {}
  for _, p in ipairs(host.call("pane.list").panes) do panes[p.id] = p end
  for _, a in ipairs(host.call("agents.list").panes) do agents[a.pane] = a end
  if of ~= s then return end
  for _, m in ipairs(s.members) do
    if m.status == "here" then
      local pane, a = panes[m.pane], agents[m.pane]
      if not pane or pane.state == "exited" then
        rules.gone(s, m, host.time())
      elseif a and a.turn then
        local state = a.status and a.status[1] and a.status[1].state
        local flight = m.flight
        stated(m, a.turn, state)
        -- the end of a message may have been missed
        if m.flight and m.flight == flight and a.turn > flight.turn
          and (state == "idle" or state == "done" or state == "error") then
          if state == "error" then rules.failed(s, m) else ended(m) end
        end
      end
    elseif m.status == "starting" and not starting[m] then
      -- the copy that started it ended before it heard where it is
      local found
      for _, p in pairs(panes) do
        if p.tag == rules.tag(s, m) and p.state ~= "exited" then
          found = p.id
        end
      end
      if found then
        rules.arrived(s, config(), m, found, host.time())
      else
        m.status = "gone"
      end
    end
  end
  pump()
end

if running() then host.after(1, reconcile) end
